import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/local/audio_metadata.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/transfer/lan_sync.dart';
import 'package:sone/src/transfer/lan_sync_oplog.dart';
import 'package:sone/src/transfer/lan_transfer.dart';
import 'package:sqlite3/sqlite3.dart';

void _exchange(SyncReplicationEngine a, SyncReplicationEngine b) {
  final aForB = a.missingOpsFor(b.versionVector);
  final bForA = b.missingOpsFor(a.versionVector);
  b.applyRemoteOps(aForB);
  a.applyRemoteOps(bForA);
}

void main() {
  group('3-peer deterministic simulation', () {
    test(
      'echo suppression: A -> B -> C -> A never re-emits or bumps local seq',
      () {
        final a = SyncReplicationEngine(
          localDeviceId: 'dev_a_linux',
          store: InMemorySyncOpStore(),
        );
        final b = SyncReplicationEngine(
          localDeviceId: 'dev_b_macos',
          store: InMemorySyncOpStore(),
        );
        final c = SyncReplicationEngine(
          localDeviceId: 'dev_c_android',
          store: InMemorySyncOpStore(),
        );

        a.recordLocal(
          kind: SyncOpKind.favorite,
          entityId: '/music/song1.flac',
          payload: {'value': true},
        );
        expect(a.store.readLocalSeq('dev_a_linux'), 1);

        _exchange(a, b);
        _exchange(b, c);
        _exchange(c, a);

        // B and C never created local ops, so their local seq stays 0.
        expect(b.store.readLocalSeq('dev_b_macos'), 0);
        expect(c.store.readLocalSeq('dev_c_android'), 0);
        expect(a.store.readLocalSeq('dev_a_linux'), 1);

        // All 3 peers converge on the exact same version vector and digest.
        expect(a.vectorDigest, b.vectorDigest);
        expect(b.vectorDigest, c.vectorDigest);
        expect(a.missingOpsFor(c.versionVector), isEmpty);
        expect(c.missingOpsFor(a.versionVector), isEmpty);
        expect(
          c
              .stateFor(SyncOpKind.favorite, '/music/song1.flac')
              ?.payload['value'],
          isTrue,
        );
      },
    );

    test(
      'concurrent edits converge deterministically via LWW (lamportTs, originDeviceId)',
      () {
        final a = SyncReplicationEngine(
          localDeviceId: 'dev_a_linux',
          store: InMemorySyncOpStore(),
        );
        final b = SyncReplicationEngine(
          localDeviceId: 'dev_b_macos',
          store: InMemorySyncOpStore(),
        );
        final c = SyncReplicationEngine(
          localDeviceId: 'dev_c_android',
          store: InMemorySyncOpStore(),
        );

        // Concurrent edits at lamportTs = 1; 'dev_c_android' > 'dev_a_linux'.
        a.recordLocal(
          kind: SyncOpKind.trackMeta,
          entityId: '/music/track.mp3',
          payload: {'title': 'From Linux', 'artist': 'Artist A'},
        );
        c.recordLocal(
          kind: SyncOpKind.trackMeta,
          entityId: '/music/track.mp3',
          payload: {'title': 'From Android', 'artist': 'Artist C'},
        );

        // Deliver in different orders to B and A.
        b.applyRemoteOps(a.missingOpsFor(b.versionVector));
        b.applyRemoteOps(c.missingOpsFor(b.versionVector));
        _exchange(a, c);
        _exchange(a, b);

        expect(
          a
              .stateFor(SyncOpKind.trackMeta, '/music/track.mp3')
              ?.payload['title'],
          'From Android',
        );
        expect(
          b
              .stateFor(SyncOpKind.trackMeta, '/music/track.mp3')
              ?.payload['title'],
          'From Android',
        );
        expect(
          c
              .stateFor(SyncOpKind.trackMeta, '/music/track.mp3')
              ?.payload['title'],
          'From Android',
        );
      },
    );

    test(
      'tombstones prevent deleted playlist from reappearing via older peer',
      () {
        final a = SyncReplicationEngine(
          localDeviceId: 'dev_a',
          store: InMemorySyncOpStore(),
        );
        final b = SyncReplicationEngine(
          localDeviceId: 'dev_b',
          store: InMemorySyncOpStore(),
        );
        final c = SyncReplicationEngine(
          localDeviceId: 'dev_c',
          store: InMemorySyncOpStore(),
        );

        a.recordLocal(
          kind: SyncOpKind.playlist,
          entityId: 'pl_1',
          payload: {'name': 'Night Drive', 'deleted': false},
        );
        _exchange(a, b);
        _exchange(a, c);

        // B deletes the playlist while C is offline.
        b.recordLocal(
          kind: SyncOpKind.playlist,
          entityId: 'pl_1',
          payload: {'name': 'Night Drive', 'deleted': true},
        );

        // Stale C tries to sync with A, then B syncs with A and C.
        _exchange(c, a);
        _exchange(b, a);
        _exchange(a, c);

        for (final peer in [a, b, c]) {
          expect(
            peer.stateFor(SyncOpKind.playlist, 'pl_1')?.payload['deleted'],
            isTrue,
          );
        }
        expect(a.vectorDigest, b.vectorDigest);
        expect(b.vectorDigest, c.vectorDigest);
      },
    );

    test(
      'out-of-order op delivery advances contiguous version vector safely',
      () {
        final a = SyncReplicationEngine(
          localDeviceId: 'dev_a',
          store: InMemorySyncOpStore(),
        );
        final b = SyncReplicationEngine(
          localDeviceId: 'dev_b',
          store: InMemorySyncOpStore(),
        );

        final op1 = a.recordLocal(
          kind: SyncOpKind.playlist,
          entityId: 'pl_1',
          payload: {'name': 'One', 'deleted': false},
        );
        final op2 = a.recordLocal(
          kind: SyncOpKind.playlist,
          entityId: 'pl_1',
          payload: {'name': 'Two', 'deleted': false},
        );
        final op3 = a.recordLocal(
          kind: SyncOpKind.playlist,
          entityId: 'pl_1',
          payload: {'name': 'Three', 'deleted': false},
        );

        // Deliver 3, then 1, then 2.
        b.applyRemoteOps([op3]);
        expect(b.versionVector['dev_a'] ?? 0, 0);
        b.applyRemoteOps([op1]);
        expect(b.versionVector['dev_a'], 1);
        b.applyRemoteOps([op2]);
        expect(b.versionVector['dev_a'], 3);
        expect(
          b.stateFor(SyncOpKind.playlist, 'pl_1')?.payload['name'],
          'Three',
        );
      },
    );
  });

  group('Authenticated loopback delta sync', () {
    test(
      'syncWithPeer exchanges ops over ChaCha20-Poly1305 and enforces syncEnabled',
      () async {
        final aliceEngine = SyncReplicationEngine(
          localDeviceId: 'alice_device_0001',
          store: InMemorySyncOpStore(),
        );
        final bobEngine = SyncReplicationEngine(
          localDeviceId: 'bob_device_000002',
          store: InMemorySyncOpStore(),
        );
        aliceEngine.recordLocal(
          kind: SyncOpKind.favorite,
          entityId: '/music/a.flac',
          payload: {'value': true},
        );
        bobEngine.recordLocal(
          kind: SyncOpKind.favorite,
          entityId: '/music/b.flac',
          payload: {'value': true},
        );

        SyncPeer? alicePeerForBob;
        SyncPeer? bobPeerForAlice;

        final alice = LanSyncService(
          deviceId: aliceEngine.localDeviceId,
          displayName: 'Alice',
          platform: 'linux',
          discoveryPort: 0,
          loopbackOnly: true,
          peerLookup: (id) =>
              alicePeerForBob?.deviceId == id ? alicePeerForBob : null,
          onPeerPaired: (peer) => alicePeerForBob = peer,
          onIncomingPairing: (_) async => true,
        )..replicationEngine = aliceEngine;

        final bob = LanSyncService(
          deviceId: bobEngine.localDeviceId,
          displayName: 'Bob',
          platform: 'android',
          discoveryPort: 0,
          loopbackOnly: true,
          peerLookup: (id) =>
              bobPeerForAlice?.deviceId == id ? bobPeerForAlice : null,
          onPeerPaired: (peer) => bobPeerForAlice = peer,
        )..replicationEngine = bobEngine;

        await alice.start();
        await bob.start();
        addTearDown(alice.stop);
        addTearDown(bob.stop);

        final paired = await bob.pairWithPeer(
          host: '127.0.0.1',
          port: alice.tcpPort,
          onConfirm: (_) async => true,
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));

        final stats = await bob.syncWithPeer(paired);
        expect(stats.received, 1);
        expect(stats.sent, 1);
        expect(aliceEngine.vectorDigest, bobEngine.vectorDigest);
        expect(
          aliceEngine
              .stateFor(SyncOpKind.favorite, '/music/b.flac')
              ?.payload['value'],
          isTrue,
        );
        expect(
          bobEngine
              .stateFor(SyncOpKind.favorite, '/music/a.flac')
              ?.payload['value'],
          isTrue,
        );

        // Second sync is a zero-op no-op.
        final second = await bob.syncWithPeer(paired);
        expect(second.received, 0);
        expect(second.sent, 0);

        // Disabled peer refuses sync.
        final disabled = paired.copyWith(syncEnabled: false);
        await expectLater(
          bob.syncWithPeer(disabled),
          throwsA(isA<LanSyncException>()),
        );
      },
    );

    test(
      'pushMediaDeltaToPeer brokers an encrypted sone-transfer:2: delta exchange',
      () async {
        SyncPeer? alicePeerForBob;
        SyncPeer? bobPeerForAlice;
        String? receivedHead;
        String? receivedBlob;

        final alice =
            LanSyncService(
                deviceId: 'alice_media_00001',
                displayName: 'Alice',
                platform: 'linux',
                discoveryPort: 0,
                loopbackOnly: true,
                peerLookup: (id) =>
                    alicePeerForBob?.deviceId == id ? alicePeerForBob : null,
                onPeerPaired: (peer) => alicePeerForBob = peer,
                onIncomingPairing: (_) async => true,
              )
              ..mediaImporter = (head, requestBlobs, isCancelled) async {
                final headBytes = await head.expand((c) => c).toList();
                receivedHead = utf8.decode(headBytes);
                final blobs = await requestBlobs(
                  () async => utf8.encode('need:track-1'),
                );
                final blobBytes = await blobs.expand((c) => c).toList();
                receivedBlob = utf8.decode(blobBytes);
              };

        final bob =
            LanSyncService(
                deviceId: 'bob_media_0000002',
                displayName: 'Bob',
                platform: 'android',
                discoveryPort: 0,
                loopbackOnly: true,
                peerLookup: (id) =>
                    bobPeerForAlice?.deviceId == id ? bobPeerForAlice : null,
                onPeerPaired: (peer) => bobPeerForAlice = peer,
              )
              ..mediaExporter = (trackPaths) => (
                head: Stream.value(utf8.encode('manifest-v2')),
                tail: (request) => Stream.value(
                  utf8.encode('blob-for:${utf8.decode(request)}'),
                ),
              );

        await alice.start();
        await bob.start();
        addTearDown(alice.stop);
        addTearDown(bob.stop);

        final paired = await bob.pairWithPeer(
          host: '127.0.0.1',
          port: alice.tcpPort,
          onConfirm: (_) async => true,
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));

        await bob.pushMediaDeltaToPeer(paired);
        expect(receivedHead, 'manifest-v2');
        expect(receivedBlob, 'blob-for:need:track-1');

        final disabled = paired.copyWith(syncEnabled: false);
        await expectLater(
          bob.pushMediaDeltaToPeer(disabled),
          throwsA(isA<LanSyncException>()),
        );
      },
    );
  });

  group('Optional metadata repair', () {
    const signature = '4096:ab:cd';
    const trackMetadata = (title: '夜に駆ける', artist: 'YOASOBI');
    late SyncReplicationEngine responderEngine;
    late SyncReplicationEngine initiatorEngine;
    late LanSyncService responder;
    late LanSyncService initiator;
    late SyncPeer paired;
    late bool rejectIncomingOps;

    setUp(() async {
      rejectIncomingOps = false;
      responderEngine = SyncReplicationEngine(
        localDeviceId: 'metadata_responder',
        store: InMemorySyncOpStore(),
        applyInTransaction: (_) {
          if (rejectIncomingOps) throw StateError('Test rejection');
        },
      );
      initiatorEngine = SyncReplicationEngine(
        localDeviceId: 'metadata_initiator',
        store: InMemorySyncOpStore(),
      );
      SyncPeer? initiatorPeer;
      final responderPaired = Completer<void>();
      responder = LanSyncService(
        deviceId: responderEngine.localDeviceId,
        displayName: 'Responder',
        platform: 'linux',
        discoveryPort: 0,
        loopbackOnly: true,
        peerLookup: (id) =>
            initiatorPeer?.deviceId == id ? initiatorPeer : null,
        onPeerPaired: (peer) {
          initiatorPeer = peer;
          responderPaired.complete();
        },
        onIncomingPairing: (_) async => true,
      )..replicationEngine = responderEngine;
      initiator = LanSyncService(
        deviceId: initiatorEngine.localDeviceId,
        displayName: 'Initiator',
        platform: 'android',
        discoveryPort: 0,
        loopbackOnly: true,
      )..replicationEngine = initiatorEngine;
      addTearDown(responder.stop);
      addTearDown(initiator.stop);
      await responder.start();
      await initiator.start();
      paired = await initiator.pairWithPeer(
        host: '127.0.0.1',
        port: responder.tcpPort,
        onConfirm: (_) async => true,
      );
      await responderPaired.future;
    });

    test(
      'only requested valid signatures and bounded metadata are delivered',
      () async {
        final filler = List.generate(
          kMaxLanMetadataRepairSignatures - 3,
          (i) => '8192:${i.toRadixString(16)}:a',
        );
        const excess = '16384:a:b';
        Set<String>? lookedUp;
        String? requestedPeer;
        String? respondedPeer;
        Set<String>? requestedOnWire;
        Map<String, ({String title, String artist})>? reply;
        initiator.requestedMetadataSignatures = (id) {
          requestedPeer = id;
          return [
            '/private/track.flac',
            signature,
            signature,
            ...filler,
            excess,
          ];
        };
        responder.lookupTrackMetadata = (requested) {
          lookedUp = requested;
          return {
            signature: trackMetadata,
            filler.first: (title: 'x' * 1025, artist: 'Too long'),
            filler.last: (title: '', artist: 'Empty title'),
            excess: (title: 'Unrequested', artist: ''),
          };
        };
        initiator.onTrackMetadataReceived = (id, requested, metadata) {
          respondedPeer = id;
          requestedOnWire = requested;
          reply = metadata;
        };

        expect(await initiator.syncWithPeer(paired), (received: 0, sent: 0));
        expect(requestedPeer, responder.deviceId);
        expect(respondedPeer, responder.deviceId);
        expect(lookedUp, {signature, ...filler});
        expect(requestedOnWire, lookedUp);
        expect(reply, {signature: trackMetadata});
      },
    );

    test('either side can omit metadata repair without breaking ops', () async {
      const entity = 'audio-key';
      responderEngine.recordLocal(
        kind: SyncOpKind.favorite,
        entityId: entity,
        payload: {'value': true},
      );
      initiator.requestedMetadataSignatures = (_) => [signature];
      final replies = <Map<String, ({String title, String artist})>>[];
      initiator.onTrackMetadataReceived = (_, _, reply) => replies.add(reply);

      // Old responder: acknowledges ops without a metadata reply field.
      expect(await initiator.syncWithPeer(paired), (received: 1, sent: 0));
      expect(replies, [isEmpty]);

      // Old initiator: sends no request field, even when lookup is supported.
      var lookupCount = 0;
      responder.lookupTrackMetadata = (_) {
        lookupCount++;
        return {signature: trackMetadata};
      };
      initiator.requestedMetadataSignatures = null;
      initiatorEngine.recordLocal(
        kind: SyncOpKind.favorite,
        entityId: entity,
        payload: {'value': false},
      );
      expect(await initiator.syncWithPeer(paired), (received: 0, sent: 1));
      expect(lookupCount, 0);
      expect(replies, hasLength(1));
      expect(initiatorEngine.vectorDigest, responderEngine.vectorDigest);
    });

    test('a failed ops commit never delivers the metadata reply', () async {
      rejectIncomingOps = true;
      var lookupCount = 0;
      var receivedCount = 0;
      responder.lookupTrackMetadata = (_) {
        lookupCount++;
        return {signature: trackMetadata};
      };
      initiator.requestedMetadataSignatures = (_) => [signature];
      initiator.onTrackMetadataReceived = (_, _, _) => receivedCount++;
      initiatorEngine.recordLocal(
        kind: SyncOpKind.favorite,
        entityId: 'audio-key',
        payload: {'value': true},
      );

      await expectLater(
        initiator.syncWithPeer(paired),
        throwsA(isA<LanSyncException>()),
      );
      expect(lookupCount, 1);
      expect(receivedCount, 0);
    });

    test('a near-limit ops frame takes precedence over metadata', () async {
      responderEngine.recordLocal(
        kind: SyncOpKind.trackMeta,
        entityId: 'audio-key',
        payload: {'title': 'x' * (4 * 1024 * 1024 - 512)},
      );
      final metadata = (title: 'x' * 1024, artist: '');
      responder.lookupTrackMetadata = (_) => {signature: metadata};
      initiator.requestedMetadataSignatures = (_) => [signature];
      final replies = <Map<String, ({String title, String artist})>>[];
      initiator.onTrackMetadataReceived = (_, _, reply) => replies.add(reply);

      expect(await initiator.syncWithPeer(paired), (received: 1, sent: 0));
      expect(await initiator.syncWithPeer(paired), (received: 0, sent: 0));
      expect(replies, [
        isEmpty,
        {signature: metadata},
      ]);
    });
  });

  group('SQLite op_log restart persistence', () {
    test(
      'survives reopen without losing vector, lamport clock, or LWW state',
      () async {
        final dir = await Directory.systemTemp.createTemp('sone_oplog_test_');
        addTearDown(() async {
          if (dir.existsSync()) await dir.delete(recursive: true);
        });
        final dbPath = '${dir.path}/local.db';

        final lib1 = await LocalLibraryController.open(
          databasePath: dbPath,
          defaultFolders: const [],
          readMetadata: (_) async => const AudioMetadata(
            title: '',
            artist: '',
            album: '',
            duration: Duration.zero,
          ),
          remoteArtworkNetwork: false,
        );
        lib1.syncEngine.recordLocal(
          kind: SyncOpKind.playlist,
          entityId: 'pl_restart',
          payload: {'name': 'Saved List', 'deleted': false},
        );
        lib1.syncEngine.applyRemoteOps([
          const SyncOp(
            originDeviceId: 'remote_peer_1234',
            seq: 1,
            lamportTs: 5,
            kind: SyncOpKind.trackMeta,
            entityId: '/music/x.mp3',
            payload: {'title': 'Edited Title', 'artist': 'Edited Artist'},
          ),
        ]);
        final digestBefore = lib1.syncEngine.vectorDigest;
        final localSeqBefore = lib1.syncEngine.store.readLocalSeq(
          lib1.syncDeviceId,
        );
        await lib1.close();

        final lib2 = await LocalLibraryController.open(
          databasePath: dbPath,
          defaultFolders: const [],
          readMetadata: (_) async => const AudioMetadata(
            title: '',
            artist: '',
            album: '',
            duration: Duration.zero,
          ),
          remoteArtworkNetwork: false,
        );
        addTearDown(lib2.close);

        expect(lib2.syncEngine.vectorDigest, digestBefore);
        expect(
          lib2.syncEngine.store.readLocalSeq(lib2.syncDeviceId),
          localSeqBefore,
        );
        expect(
          lib2.syncEngine.store.readLamportClock(),
          greaterThanOrEqualTo(5),
        );
        expect(
          lib2.syncEngine
              .stateFor(SyncOpKind.trackMeta, '/music/x.mp3')
              ?.payload['title'],
          'Edited Title',
        );
        expect(
          lib2.syncEngine
              .stateFor(SyncOpKind.playlist, 'pl_restart')
              ?.payload['name'],
          'Saved List',
        );
      },
    );

    test(
      'local playlist create, rename, and delete emit real sync ops and apply remotely without echoing',
      () async {
        final dir = await Directory.systemTemp.createTemp('sone_live_sync_');
        addTearDown(() async {
          if (dir.existsSync()) await dir.delete(recursive: true);
        });
        AudioMetadata emptyMeta(String _) => const AudioMetadata(
          title: '',
          artist: '',
          album: '',
          duration: Duration.zero,
        );
        final alice = await LocalLibraryController.open(
          databasePath: '${dir.path}/alice.db',
          defaultFolders: const [],
          readMetadata: (path) async => emptyMeta(path),
          remoteArtworkNetwork: false,
        );
        final bob = await LocalLibraryController.open(
          databasePath: '${dir.path}/bob.db',
          defaultFolders: const [],
          readMetadata: (path) async => emptyMeta(path),
          remoteArtworkNetwork: false,
        );
        addTearDown(alice.close);
        addTearDown(bob.close);

        final created = alice.createPlaylist('Road Trip');
        expect(created, isNotNull);
        alice.renamePlaylist(created!.id, 'Late Night Drive');

        bob.syncEngine.applyRemoteOps(
          alice.syncEngine.missingOpsFor(bob.syncEngine.versionVector),
        );
        expect(bob.syncEngine.store.readLocalSeq(bob.syncDeviceId), 0);
        expect(
          bob.userPlaylists.where((p) => p.id == created.id).firstOrNull?.name,
          'Late Night Drive',
        );

        alice.deletePlaylist(created.id);
        bob.syncEngine.applyRemoteOps(
          alice.syncEngine.missingOpsFor(bob.syncEngine.versionVector),
        );
        expect(bob.userPlaylists.where((p) => p.id == created.id), isEmpty);
      },
    );

    test(
      'same path with different audio_sig never mutates foreign track on remote sync',
      () async {
        final dir = await Directory.systemTemp.createTemp('sone_path_sig_');
        addTearDown(() async {
          if (dir.existsSync()) await dir.delete(recursive: true);
        });
        final sharedFolder = Directory('${dir.path}/Music')..createSync();
        final sharedFile = File('${sharedFolder.path}/01.wav');

        Future<LocalLibraryController> openProfile(String name) =>
            LocalLibraryController.open(
              databasePath: '${dir.path}/$name.db',
              defaultFolders: [
                LocalFolder(
                  path: sharedFolder.path,
                  label: 'Music',
                  addedAtMs: 0,
                ),
              ],
              readMetadata: (_) async => const AudioMetadata(
                title: 'Track',
                artist: 'Artist',
                album: 'Album',
                duration: Duration(seconds: 10),
              ),
              remoteArtworkNetwork: false,
            );

        sharedFile.writeAsBytesSync(
          List<int>.generate(1024, (i) => (i * 3 + 1) % 251),
        );
        final a = await openProfile('a');
        addTearDown(a.close);
        await a.rescan(restoreRemoved: false);

        // Replace 01.wav with completely different audio for B's initial index.
        sharedFile.writeAsBytesSync(
          List<int>.generate(1024, (i) => (i * 17 + 9) % 251),
        );
        final b = await openProfile('b');
        addTearDown(b.close);
        await b.rescan(restoreRemoved: false);

        await a.updateTrackMetadata(
          path: sharedFile.path,
          title: 'Only A',
          artist: 'Artist A',
        );
        a.setFavorite(sharedFile.path, true);
        a.removeTracks({sharedFile.path});

        b.syncEngine.applyRemoteOps(
          a.syncEngine.missingOpsFor(b.syncEngine.versionVector),
        );
        await b.rescan(restoreRemoved: false);

        expect(b.tracks, hasLength(1));
        expect(b.tracks.single.title, 'Track');
        expect(b.favoritePaths, isEmpty);
        expect(b.hiddenLocalFilesCount, 0);
      },
    );

    test(
      'stale media delta preserves synced metadata, favorites, tombstones, and unified playlists',
      () async {
        final dir = await Directory.systemTemp.createTemp('sone_media_lww_');
        addTearDown(() async {
          if (dir.existsSync()) await dir.delete(recursive: true);
        });
        final folderA = Directory('${dir.path}/a_music')..createSync();
        final folderB = Directory('${dir.path}/b_music')..createSync();
        final folderC = Directory('${dir.path}/c_music')..createSync();
        final wavBytes = List<int>.generate(1024, (i) => (i * 19 + 5) % 251);
        final deletedBytes = List<int>.generate(
          1024,
          (i) => (i * 23 + 7) % 251,
        );

        final aWav = File('${folderA.path}/alpha.wav')
          ..writeAsBytesSync(wavBytes);
        final bWav = File('${folderB.path}/beta.wav')
          ..writeAsBytesSync(wavBytes);
        File('${folderC.path}/gamma.wav').writeAsBytesSync(wavBytes);
        final aDel = File('${folderA.path}/del.wav')
          ..writeAsBytesSync(deletedBytes);
        final bDel = File('${folderB.path}/del.wav')
          ..writeAsBytesSync(deletedBytes);
        final cDel = File('${folderC.path}/del.wav')
          ..writeAsBytesSync(deletedBytes);

        Future<LocalLibraryController> openLib(String name, Directory folder) =>
            LocalLibraryController.open(
              databasePath: '${dir.path}/$name/local.sqlite',
              defaultFolders: [
                LocalFolder(path: folder.path, label: 'Music', addedAtMs: 0),
              ],
              readMetadata: (path) async => AudioMetadata(
                title: path.split('/').last,
                artist: '',
                album: '',
                duration: const Duration(seconds: 30),
              ),
              remoteArtworkNetwork: false,
            );

        final a = await openLib('a', folderA);
        final b = await openLib('b', folderB);
        final c = await openLib('c', folderC);
        addTearDown(a.close);
        addTearDown(b.close);
        addTearDown(c.close);

        await a.rescan(restoreRemoved: false);
        await b.rescan(restoreRemoved: false);
        await c.rescan(restoreRemoved: false);

        Future<void> pushMedia(
          LocalLibraryController sender,
          LocalLibraryController receiver,
        ) async {
          final offer = await LanReceiver.openExchange(
            loopbackOnly: true,
            receive: (head, requestBlobs, isCancelled) async {
              await receiver.importLibraryDelta(
                head,
                requestBlobs,
                isCancelled: isCancelled,
                preserveSyncState: true,
              );
            },
          );
          try {
            final done = offer.done..ignore();
            final peer = await LanSender.connect(
              offer.code,
              allowLoopback: true,
            );
            try {
              final delta = sender.exportLibraryDelta();
              await peer.sendExchange(head: delta.head, tail: delta.tail);
              await done;
            } finally {
              await peer.close();
            }
          } finally {
            await offer.close();
          }
        }

        // 1. A edits alpha.wav, favorites it, creates a playlist, and deletes del.wav.
        await a.updateTrackMetadata(
          path: aWav.path,
          title: 'Synced Name',
          artist: 'Synced Artist',
        );
        a.setFavorite(aWav.path, true);
        final pl = a.createPlaylist('Shared Mix', initialTrackKey: aWav.path)!;
        a.removeTracks({aDel.path});

        // Sync ops A -> B.
        b.syncEngine.applyRemoteOps(
          a.syncEngine.missingOpsFor(b.syncEngine.versionVector),
        );
        expect(b.trackForPath(bWav.path)?.title, 'Synced Name');
        expect(b.trackForPath(bWav.path)?.artist, 'Synced Artist');
        expect(b.favoritePaths, contains(bWav.path));
        expect(b.userPlaylists.single.id, pl.id);
        expect(b.userPlaylists.single.trackKeys, [bWav.path]);
        expect(b.tracks.map((t) => t.localPath), isNot(contains(bDel.path)));

        // 2. Stale C sends media delta to B: must NOT clobber metadata/favorite or resurrect del.wav.
        await pushMedia(c, b);
        expect(b.trackForPath(bWav.path)?.title, 'Synced Name');
        expect(b.trackForPath(bWav.path)?.artist, 'Synced Artist');
        expect(b.favoritePaths, contains(bWav.path));
        expect(b.tracks.map((t) => t.localPath), isNot(contains(bDel.path)));
        expect(
          Directory('${dir.path}/b/transferred_music').existsSync(),
          isFalse,
        );

        // 3. B removes its local beta.wav from the playlist -> op propagates back to A.
        b.removeTrackFromPlaylist(pl.id, bWav.path);
        a.syncEngine.applyRemoteOps(
          b.syncEngine.missingOpsFor(a.syncEngine.versionVector),
        );
        expect(a.userPlaylists.single.trackKeys, isEmpty);

        // 4. A restores del.wav -> syncs to B -> B sees del.wav again!
        await a.restoreHiddenLocalFile(aDel.path);
        b.syncEngine.applyRemoteOps(
          a.syncEngine.missingOpsFor(b.syncEngine.versionVector),
        );
        await b.rescan(restoreRemoved: false);
        expect(b.tracks.map((t) => t.localPath), contains(bDel.path));
        expect(b.hiddenLocalFilesCount, 0);

        // 5. Also verify playlist created on A -> transferred via media delta -> synced via op_log -> deleted on A leaves 0 playlists on B!
        final pl2 = a.createPlaylist(
          'Transfer First',
          initialTrackKey: aWav.path,
        )!;
        await pushMedia(a, c);
        expect(c.userPlaylists, hasLength(2));
        c.syncEngine.applyRemoteOps(
          a.syncEngine.missingOpsFor(c.syncEngine.versionVector),
        );
        expect(c.userPlaylists.where((p) => p.id == pl2.id), hasLength(1));
        a.deletePlaylist(pl2.id);
        c.syncEngine.applyRemoteOps(
          a.syncEngine.missingOpsFor(c.syncEngine.versionVector),
        );
        expect(c.userPlaylists.where((p) => p.id == pl2.id), isEmpty);

        // 6. Reverse order: deletion arrives on a fresh peer before media delta.
        final d = await openLib(
          'd',
          Directory('${dir.path}/d_music')..createSync(),
        );
        addTearDown(d.close);
        a.removeTracks({aDel.path});
        d.syncEngine.applyRemoteOps(
          a.syncEngine.missingOpsFor(d.syncEngine.versionVector),
        );
        expect(d.hiddenLocalFilesCount, 0); // Foreign path from A never added!
        await pushMedia(c, d);
        expect(d.tracks.map((t) => t.localPath), isNot(contains(cDel.path)));
        expect(
          d.tracks,
          hasLength(1),
        ); // Only wavBytes imported, not deletedBytes!
      },
    );

    test(
      'explicit rescan preserves a remote tombstone but restores a local removal',
      () async {
        final dir = await Directory.systemTemp.createTemp(
          'sone_tombstone_src_',
        );
        addTearDown(() async {
          if (dir.existsSync()) await dir.delete(recursive: true);
        });

        final folderA = Directory('${dir.path}/a_music')..createSync();
        final folderB = Directory('${dir.path}/b_music')..createSync();
        final wavBytes = List<int>.generate(1024, (i) => (i * 31 + 3) % 251);
        final aTrack = File('${folderA.path}/song.wav')
          ..writeAsBytesSync(wavBytes);
        final bTrack = File('${folderB.path}/song.wav')
          ..writeAsBytesSync(wavBytes);

        Future<LocalLibraryController> openLib(String name, Directory folder) =>
            LocalLibraryController.open(
              databasePath: '${dir.path}/$name/local.sqlite',
              defaultFolders: [
                LocalFolder(path: folder.path, label: 'Music', addedAtMs: 0),
              ],
              readMetadata: (path) async => AudioMetadata(
                title: path.split('/').last,
                artist: '',
                album: '',
                duration: const Duration(seconds: 30),
              ),
              remoteArtworkNetwork: false,
            );

        final a = await openLib('a', folderA);
        final b = await openLib('b', folderB);
        addTearDown(a.close);
        addTearDown(b.close);

        await a.rescan(restoreRemoved: false);
        await b.rescan(restoreRemoved: false);
        expect(a.libraryMediaDigest, b.libraryMediaDigest);

        // A removes the track; B receives the versioned tombstone.
        a.removeTracks({aTrack.path});
        b.syncEngine.applyRemoteOps(
          a.syncEngine.missingOpsFor(b.syncEngine.versionVector),
        );
        expect(a.tracks, isEmpty);
        expect(b.tracks, isEmpty);
        expect(b.hiddenLocalFilesCount, 1);

        // An explicit rescan on B must not clear a deletion replicated from A
        // nor emit a competing restore operation.
        final bSeqBefore = b.syncEngine.store.readLocalSeq(b.syncDeviceId);
        await b.rescan(restoreRemoved: true);
        expect(b.tracks, isEmpty);
        expect(b.hiddenLocalFilesCount, 1);
        expect(b.syncEngine.store.readLocalSeq(b.syncDeviceId), bSeqBefore);

        // The deletion owner's explicit rescan still restores and propagates.
        await a.rescan(restoreRemoved: true);
        expect(a.tracks.single.localPath, aTrack.path);
        b.syncEngine.applyRemoteOps(
          a.syncEngine.missingOpsFor(b.syncEngine.versionVector),
        );
        await b.rescan(restoreRemoved: false);
        expect(b.tracks.single.localPath, bTrack.path);
        expect(b.hiddenLocalFilesCount, 0);
        expect(a.libraryMediaDigest, b.libraryMediaDigest);
      },
    );

    test(
      'rescan(restoreRemoved: true) notifies peers, tombstones block future scans, and failed catalog apply rolls back op-log atomically',
      () async {
        final dir = await Directory.systemTemp.createTemp('sone_sync_fixes_');
        addTearDown(() async {
          if (dir.existsSync()) await dir.delete(recursive: true);
        });

        final folderA = Directory('${dir.path}/a_music')..createSync();
        final folderB = Directory('${dir.path}/b_music')..createSync();
        final folderC = Directory('${dir.path}/c_music')..createSync();
        final wavBytes = List<int>.generate(1024, (i) => (i * 29 + 7) % 251);
        final aTrack = File('${folderA.path}/song.wav')
          ..writeAsBytesSync(wavBytes);
        final bTrack = File('${folderB.path}/song.wav')
          ..writeAsBytesSync(wavBytes);
        final cTrackPath = '${folderC.path}/song.wav';

        Future<LocalLibraryController> openLib(String name, Directory folder) =>
            LocalLibraryController.open(
              databasePath: '${dir.path}/$name/local.sqlite',
              defaultFolders: [
                LocalFolder(path: folder.path, label: 'Music', addedAtMs: 0),
              ],
              readMetadata: (path) async => AudioMetadata(
                title: path.split('/').last,
                artist: '',
                album: '',
                duration: const Duration(seconds: 1),
              ),
              remoteArtworkNetwork: false,
            );

        final a = await openLib('a', folderA);
        final b = await openLib('b', folderB);
        final c = await openLib('c', folderC);
        addTearDown(a.close);
        addTearDown(b.close);
        addTearDown(c.close);

        await a.rescan(restoreRemoved: false);
        await b.rescan(restoreRemoved: false);
        await c.rescan(restoreRemoved: false);

        // 1. Delete on A -> B removes, C stores tombstone before file exists.
        a.removeTracks({aTrack.path});
        b.syncEngine.applyRemoteOps(
          a.syncEngine.missingOpsFor(b.syncEngine.versionVector),
        );
        c.syncEngine.applyRemoteOps(
          a.syncEngine.missingOpsFor(c.syncEngine.versionVector),
        );
        expect(b.tracks, isEmpty);

        // File later arrives on C and background rescan runs: active tombstone
        // must keep it out of C's visible catalog.
        File(cTrackPath).writeAsBytesSync(wavBytes);
        await c.rescan(restoreRemoved: false);
        expect(c.tracks, isEmpty);
        expect(c.hiddenLocalFilesCount, 1);

        // 2. Explicit rescan(restoreRemoved: true) on A notifies B and C.
        await a.rescan(restoreRemoved: true);
        expect(a.tracks.map((t) => t.localPath), [aTrack.path]);

        final restoreOpsForB = a.syncEngine.missingOpsFor(
          b.syncEngine.versionVector,
        );
        expect(
          restoreOpsForB.where(
            (op) =>
                op.kind == SyncOpKind.trackDelete &&
                op.payload['deleted'] == false,
          ),
          isNotEmpty,
        );
        b.syncEngine.applyRemoteOps(restoreOpsForB);
        c.syncEngine.applyRemoteOps(
          a.syncEngine.missingOpsFor(c.syncEngine.versionVector),
        );
        await b.rescan(restoreRemoved: false);
        await c.rescan(restoreRemoved: false);
        expect(b.tracks.map((t) => t.localPath), [bTrack.path]);
        expect(c.tracks.map((t) => t.localPath), [cTrackPath]);
        expect(b.hiddenLocalFilesCount, 0);
        expect(c.hiddenLocalFilesCount, 0);

        // 3. Failure inside catalog application rolls back op-log & vector atomically.
        final created = a.createPlaylist('Atomic Playlist')!;
        await b.close();
        final bDbPath = '${dir.path}/b/local.sqlite';
        final rawB = sqlite3.open(bDbPath);
        rawB.execute('''
          CREATE TRIGGER fail_user_playlist
          BEFORE INSERT ON user_playlist
          BEGIN
            SELECT RAISE(ABORT, 'injected playlist failure');
          END;
        ''');
        rawB.dispose();

        final bGuarded = await openLib('b', folderB);
        addTearDown(bGuarded.close);
        final beforeVector = Map<String, int>.of(
          bGuarded.syncEngine.versionVector,
        );
        expect(
          () => bGuarded.syncEngine.applyRemoteOps(
            a.syncEngine.missingOpsFor(bGuarded.syncEngine.versionVector),
          ),
          throwsA(anything),
        );
        await bGuarded.close();

        final rawB2 = sqlite3.open(bDbPath);
        rawB2.execute('DROP TRIGGER fail_user_playlist');
        rawB2.dispose();

        final bRecovered = await openLib('b', folderB);
        addTearDown(bRecovered.close);
        expect(bRecovered.userPlaylists, isEmpty);
        expect(bRecovered.syncEngine.versionVector, beforeVector);
        final retryOps = a.syncEngine.missingOpsFor(
          bRecovered.syncEngine.versionVector,
        );
        expect(retryOps.map((op) => op.entityId), contains(created.id));
        bRecovered.syncEngine.applyRemoteOps(retryOps);
        expect(bRecovered.userPlaylists.map((p) => p.id), contains(created.id));
      },
    );
  });
}
