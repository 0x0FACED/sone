import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/local/audio_metadata.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/local/remote_lyrics.dart';
import 'package:sone/src/lyrics.dart';
import 'package:sone/src/transfer/lan_sync.dart';
import 'package:sone/src/transfer/lan_sync_controller.dart';
import 'package:sone/src/transfer/lan_sync_oplog.dart';

void main() {
  test('only explicit LAN sync choices survive service restarts', () async {
    final dir = Directory.systemTemp.createTempSync('sone_sync_setting_');
    addTearDown(() => dir.deleteSync(recursive: true));
    Future<void> session(
      bool enabled, [
      Future<void> Function(LanSyncController)? action,
    ]) async {
      final local = LocalLibraryController.openSync(
        databasePath: '${dir.path}/local.sqlite',
      );
      final sync = LanSyncController(
        localLibrary: local,
        discoveryPort: 0,
        loopbackOnly: true,
      );
      try {
        expect(sync.enabled, enabled);
        await action?.call(sync);
      } finally {
        await sync.stop();
        sync.dispose();
        await local.close();
      }
    }

    await session(false, (sync) => sync.setEnabled(true));
    await session(true, (sync) async {
      await sync.setEnabled(false);
      await sync.refreshDiscovery();
      expect(sync.isRunning, isTrue);
    });
    await session(false);
  });

  test(
    'equal sync vectors still heal a legacy filename without emitting an edit',
    () async {
      final dir = Directory.systemTemp.createTempSync('sone_repair_');
      addTearDown(() => dir.deleteSync(recursive: true));
      LocalLibraryController library(String name) {
        final lib = LocalLibraryController.openSync(
          databasePath: '${dir.path}/$name/local.sqlite',
          defaultFolders: const [],
        );
        addTearDown(lib.close);
        return lib;
      }

      final damaged = library('received');
      final healthy = library('source');
      final receiverDir = await damaged.ensureTransferredMusicDirectory();
      final file = File('${receiverDir.path}/sone-transfer-Sample-108.mp3')
        ..writeAsBytesSync(List.generate(2048, (i) => i % 251));
      await damaged.registerTransferredTrack(file.path);
      final original = file.copySync('${dir.path}/source/Original.mp3');
      await healthy.importExternalTrack(
        original.path,
        folderPath: original.parent.path,
        fallbackTitle: 'Original',
        fallbackArtist: 'Artist',
      );
      expect(damaged.tracks.single.title, 'sone-transfer-Sample-108');
      expect(damaged.libraryMediaDigest, healthy.libraryMediaDigest);
      final before = damaged.syncEngine.vectorDigest;
      expect(before, healthy.syncEngine.vectorDigest);

      final source = await _startLoopbackSync(healthy);
      final receiver = await _startLoopbackSync(damaged);
      final repaired = Completer<void>();
      damaged.addListener(() {
        if (!repaired.isCompleted &&
            damaged.tracks.single.title == 'Original') {
          repaired.complete();
        }
      });
      await receiver.pairWith(
        await receiver.probeEndpoint('127.0.0.1:${source.tcpPort}'),
      );
      await repaired.future.timeout(const Duration(seconds: 8));
      expect(damaged.tracks.single.artist, 'Artist');
      expect(damaged.tracks.single.localPath, file.path);
      expect(damaged.syncEngine.vectorDigest, before);
      expect(damaged.pendingSyncMediaForPeer(source.deviceId), isEmpty);
      expect(damaged.missingTransferMetadata, isEmpty);
    },
  );

  test(
    'legacy transfer tags survive rescan and restore but not audio replacement',
    () async {
      final dir = Directory.systemTemp.createTempSync('sone_scan_tags_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final lib = LocalLibraryController.openSync(
        databasePath: '${dir.path}/local.sqlite',
        defaultFolders: const [],
      );
      addTearDown(lib.close);
      final managed = await lib.ensureTransferredMusicDirectory();
      final file = File('${managed.path}/sone-transfer-Sample-109.mp3')
        ..writeAsBytesSync(List.filled(1024, 5));
      await lib.importExternalTrack(
        file.path,
        folderPath: managed.path,
        isTransferredMedia: true,
        fallbackTitle: 'Original',
        fallbackArtist: 'Artist',
      );
      file.setLastModifiedSync(DateTime.utc(2020));
      await lib.rescan(restoreRemoved: false);
      expect(lib.tracks.single.title, 'Original');
      lib.removeTracks({file.path});
      await lib.restoreHiddenLocalFile(file.path);
      expect(lib.tracks.single.title, 'Original');
      expect(lib.tracks.single.artist, 'Artist');
      file.writeAsBytesSync(List.filled(2048, 7));
      await lib.rescan(restoreRemoved: false);
      expect(lib.tracks.single.title, 'sone-transfer-Sample-109');
      expect(lib.tracks.single.artist, isEmpty);
    },
  );

  test(
    'late metadata replies cannot override edits, removals or unrelated filenames',
    () async {
      final dir = Directory.systemTemp.createTempSync('sone_late_tags_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final lib = LocalLibraryController.openSync(
        databasePath: '${dir.path}/local.sqlite',
        defaultFolders: const [],
      );
      addTearDown(lib.close);
      final managed = await lib.ensureTransferredMusicDirectory();
      Future<String> add(int i) async {
        final file = File('${managed.path}/sone-transfer-Sample-$i.mp3')
          ..writeAsBytesSync(List.filled(2048, i));
        await lib.registerTransferredTrack(file.path);
        return file.path;
      }

      final edited = await add(1);
      final removed = await add(2);
      final damaged = await add(3);
      final ordinary = File('${dir.path}/sone-transfer-Sample-4.mp3')
        ..writeAsBytesSync(List.filled(2048, 4));
      await lib.importExternalTrack(ordinary.path, folderPath: dir.path);
      final replies = {
        for (final sig in lib.missingTransferMetadata)
          sig: (title: 'Recovered', artist: 'Source'),
      };
      expect(replies, hasLength(3));
      await lib.updateTrackMetadata(
        path: edited,
        title: 'Pinned',
        artist: 'Mine',
      );
      lib.removeTracks({removed});
      lib.repairTransferMetadata(replies);
      expect(lib.trackForPath(edited)!.title, 'Pinned');
      expect(lib.trackForPath(removed), isNull);
      expect(lib.trackForPath(damaged)!.title, 'Recovered');
      expect(lib.trackForPath(ordinary.path)!.title, 'sone-transfer-Sample-4');
    },
  );

  group('SyncAnnouncement', () {
    test('round-trips valid announcement payload', () {
      const original = SyncAnnouncement(
        deviceId: '0123456789abcdef0123456789abcdef',
        displayName: 'Arch Desktop',
        platform: 'linux',
        port: 41234,
        vectorDigest: 'abc123',
        mediaDigest: 'media456',
      );
      final encoded = original.encode();
      final decoded = SyncAnnouncement.tryDecode(encoded);
      expect(decoded, isNotNull);
      expect(decoded!.deviceId, original.deviceId);
      expect(decoded.displayName, original.displayName);
      expect(decoded.platform, original.platform);
      expect(decoded.port, original.port);
      expect(decoded.protocolVersion, kLanSyncProtocolVersion);
      expect(decoded.vectorDigest, original.vectorDigest);
      expect(decoded.mediaDigest, original.mediaDigest);
    });

    test('rejects invalid payload, wrong version, and bad port', () {
      expect(SyncAnnouncement.tryDecode(const []), isNull);
      expect(
        SyncAnnouncement.tryDecode(
          const SyncAnnouncement(
            deviceId: '0123456789abcdef',
            displayName: 'Bad',
            platform: 'linux',
            port: 80,
          ).encode(),
        ),
        isNull,
      );
      expect(
        SyncAnnouncement.tryDecode(
          const SyncAnnouncement(
            deviceId: '0123456789abcdef',
            displayName: 'Old',
            platform: 'linux',
            port: 41234,
            protocolVersion: 99,
          ).encode(),
        ),
        isNull,
      );
    });
  });

  group('helpers', () {
    test('parseSyncEndpoint accepts private IPv4 and optional loopback', () {
      expect(parseSyncEndpoint('192.168.1.42:47831'), (
        host: '192.168.1.42',
        port: 47831,
      ));
      expect(parseSyncEndpoint('127.0.0.1:47831'), isNull);
      expect(parseSyncEndpoint('127.0.0.1:47831', allowLoopback: true), (
        host: '127.0.0.1',
        port: 47831,
      ));
      expect(parseSyncEndpoint('8.8.8.8:47831', allowLoopback: true), isNull);
      expect(parseSyncEndpoint('192.168.1.42:80'), isNull);
    });

    test('formatPairingCode groups 6 digits cleanly', () {
      expect(formatPairingCode('123456'), '123 456');
      expect(formatPairingCode('123 456'), '123 456');
    });

    test('SyncPeer.toString does not leak peerKeyBase64', () {
      const secret = 'SUPER_SECRET_BASE64_KEY_NEVER_LOG_THIS';
      const peer = SyncPeer(
        deviceId: 'peer-device-1234',
        displayName: 'Pixel',
        platform: 'android',
        lastHost: '192.168.1.50',
        lastPort: 44000,
        peerKeyBase64: secret,
        syncEnabled: true,
        pairedAt: 1,
        lastSeenAt: 2,
      );
      expect(peer.toString(), isNot(contains(secret)));
    });
  });

  group('LanSyncService loopback probe and pairing', () {
    test('direct TCP probe discovers peer identity', () async {
      final alice = LanSyncService(
        deviceId: generateSyncDeviceId(),
        displayName: 'Alice Linux',
        platform: 'linux',
        discoveryPort: 0,
        loopbackOnly: true,
        vectorDigestProvider: () => 'v1-abc',
      );
      final bob = LanSyncService(
        deviceId: generateSyncDeviceId(),
        displayName: 'Bob Mac',
        platform: 'macos',
        discoveryPort: 0,
        loopbackOnly: true,
      );
      await alice.start();
      await bob.start();
      addTearDown(alice.stop);
      addTearDown(bob.stop);

      final discovered = await bob.probePeer('127.0.0.1', alice.tcpPort);
      expect(discovered.deviceId, alice.deviceId);
      expect(discovered.displayName, 'Alice Linux');
      expect(discovered.platform, 'linux');
      expect(discovered.port, alice.tcpPort);
      expect(discovered.vectorDigest, 'v1-abc');
      expect(bob.discoveredPeers.map((p) => p.deviceId), [alice.deviceId]);
    });

    test(
      'X25519 pairing matches 6-digit code, derives identical peerKey, and verifies session',
      () async {
        SyncPeer? aliceStored;
        SyncPeer? bobStored;
        String? aliceCode;
        String? bobCode;

        final alice = LanSyncService(
          deviceId: generateSyncDeviceId(),
          displayName: 'Alice Linux',
          platform: 'linux',
          discoveryPort: 0,
          loopbackOnly: true,
          peerLookup: (id) => aliceStored?.deviceId == id ? aliceStored : null,
          onPeerPaired: (peer) => aliceStored = peer,
          onIncomingPairing: (request) async {
            aliceCode = request.verificationCode;
            return true;
          },
        );
        final bob = LanSyncService(
          deviceId: generateSyncDeviceId(),
          displayName: 'Bob Android',
          platform: 'android',
          discoveryPort: 0,
          loopbackOnly: true,
          peerLookup: (id) => bobStored?.deviceId == id ? bobStored : null,
          onPeerPaired: (peer) => bobStored = peer,
        );
        await alice.start();
        await bob.start();
        addTearDown(alice.stop);
        addTearDown(bob.stop);

        final pairedByBob = await bob.pairWithPeer(
          host: '127.0.0.1',
          port: alice.tcpPort,
          onConfirm: (request) async {
            bobCode = request.verificationCode;
            return true;
          },
        );

        // Allow responder to finish persisting after reading initiator proof.
        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(aliceCode, isNotNull);
        expect(bobCode, isNotNull);
        expect(aliceCode, bobCode);
        expect(aliceCode!.length, 6);
        expect(aliceStored, isNotNull);
        expect(bobStored, isNotNull);
        expect(pairedByBob.deviceId, alice.deviceId);
        expect(aliceStored!.peerKeyBase64, bobStored!.peerKeyBase64);

        final verified = await bob.verifyPairedPeer(pairedByBob);
        expect(verified, isTrue);

        // Tampered key must fail authentication.
        final wrongKeyPeer = pairedByBob.copyWith(
          peerKeyBase64: '${List.filled(43, 'A').join()}=',
        );
        expect(await bob.verifyPairedPeer(wrongKeyPeer), isFalse);
      },
    );

    test('rejected pairing does not persist peer on either side', () async {
      SyncPeer? aliceStored;
      SyncPeer? bobStored;

      final alice = LanSyncService(
        deviceId: generateSyncDeviceId(),
        displayName: 'Alice Linux',
        platform: 'linux',
        discoveryPort: 0,
        loopbackOnly: true,
        onPeerPaired: (peer) => aliceStored = peer,
        onIncomingPairing: (_) async => false,
      );
      final bob = LanSyncService(
        deviceId: generateSyncDeviceId(),
        displayName: 'Bob Android',
        platform: 'android',
        discoveryPort: 0,
        loopbackOnly: true,
        onPeerPaired: (peer) => bobStored = peer,
      );
      await alice.start();
      await bob.start();
      addTearDown(alice.stop);
      addTearDown(bob.stop);

      await expectLater(
        bob.pairWithPeer(
          host: '127.0.0.1',
          port: alice.tcpPort,
          onConfirm: (_) async => true,
        ),
        throwsA(isA<LanSyncException>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(aliceStored, isNull);
      expect(bobStored, isNull);
    });
  });

  group('LocalLibraryController sync persistence', () {
    test('persists deviceId and sync_peer CRUD across reopen', () async {
      final dir = await Directory.systemTemp.createTemp('sone_sync_test_');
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
      final deviceId = lib1.syncDeviceId;
      expect(deviceId.length, 32);

      const peer = SyncPeer(
        deviceId: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        displayName: 'Phone',
        platform: 'android',
        lastHost: '192.168.1.99',
        lastPort: 45123,
        peerKeyBase64: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb=',
        syncEnabled: true,
        pairedAt: 1000,
        lastSeenAt: 2000,
      );
      lib1.upsertSyncPeer(peer);
      lib1.setSyncPeerEnabled(deviceId: peer.deviceId, enabled: false);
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

      expect(lib2.syncDeviceId, deviceId);
      expect(lib2.syncPeers, hasLength(1));
      final loaded = lib2.syncPeers.first;
      expect(loaded.deviceId, peer.deviceId);
      expect(loaded.displayName, 'Phone');
      expect(loaded.lastHost, '192.168.1.99');
      expect(loaded.lastPort, 45123);
      expect(loaded.peerKeyBase64, peer.peerKeyBase64);
      expect(loaded.syncEnabled, isFalse);

      lib2.removeSyncPeer(peer.deviceId);
      expect(lib2.syncPeers, isEmpty);
    });
  });

  group('Single-track LAN drop', () {
    test('sanitizeDropFileName strips directory traversal', () {
      expect(sanitizeDropFileName('../../evil/path/song.mp3'), 'song.mp3');
      expect(sanitizeDropFileName(r'C:\Users\me\track.flac'), 'track.flac');
      expect(sanitizeDropFileName(''), 'track.mp3');
    });

    test(
      'accept saves exact bytes atomically; decline writes nothing',
      () async {
        final dir = await Directory.systemTemp.createTemp('sone_drop_test_');
        final recvDir = Directory('${dir.path}/received')..createSync();
        addTearDown(() async {
          if (dir.existsSync()) await dir.delete(recursive: true);
        });
        final payloadBytes = List<int>.generate(150000, (i) => i % 251);
        final sourceFile = File('${dir.path}/gift.mp3')
          ..writeAsBytesSync(payloadBytes);

        IncomingTrackOffer? seenOffer;
        String? savedPath;
        var shouldAccept = true;

        final receiver = LanSyncService(
          deviceId: generateSyncDeviceId(),
          displayName: 'Wife Phone',
          platform: 'android',
          discoveryPort: 0,
          loopbackOnly: true,
        );
        receiver.receiveDirectoryProvider = () async => recvDir;
        receiver.onIncomingTrackOffer = (offer) async {
          seenOffer = offer;
          return shouldAccept;
        };
        receiver.onTrackReceived = (path) async {
          savedPath = path;
        };

        final sender = LanSyncService(
          deviceId: generateSyncDeviceId(),
          displayName: 'My Laptop',
          platform: 'linux',
          discoveryPort: 0,
          loopbackOnly: true,
        );

        await receiver.start();
        await sender.start();
        addTearDown(receiver.stop);
        addTearDown(sender.stop);

        // 1. Accepted send.
        final accepted = await sender.sendTrackToDevice(
          host: '127.0.0.1',
          port: receiver.tcpPort,
          filePath: sourceFile.path,
          title: 'Cool Track',
          artist: 'Artist',
        );
        expect(accepted, isTrue);
        expect(seenOffer, isNotNull);
        expect(seenOffer!.senderName, 'My Laptop');
        expect(seenOffer!.title, 'Cool Track');
        expect(seenOffer!.sizeBytes, payloadBytes.length);
        expect(savedPath, isNotNull);
        expect(File(savedPath!).readAsBytesSync(), payloadBytes);

        // 2. Declined send writes no second file.
        shouldAccept = false;
        final beforeCount = recvDir.listSync().length;
        final declined = await sender.sendTrackToDevice(
          host: '127.0.0.1',
          port: receiver.tcpPort,
          filePath: sourceFile.path,
          title: 'Skip Me',
          artist: 'Artist',
        );
        expect(declined, isFalse);
        expect(recvDir.listSync().length, beforeCount);
      },
    );

    test(
      'LanSyncController registers dropped track before sender ack and across rescan/reopen',
      () async {
        final dir = await Directory.systemTemp.createTemp('sone_drop_reg_');
        addTearDown(() async {
          if (dir.existsSync()) await dir.delete(recursive: true);
        });
        final sourceFile = File('${dir.path}/Other.wav')
          ..writeAsBytesSync(List<int>.generate(2048, (i) => i % 251));

        final receiverDb = '${dir.path}/recv/local.sqlite';
        final receiverLib = await LocalLibraryController.open(
          databasePath: receiverDb,
          defaultFolders: const [],
          readMetadata: (path) async => AudioMetadata(
            title: path.split('/').last,
            artist: 'Tester',
            album: '',
            duration: const Duration(seconds: 5),
          ),
          remoteArtworkNetwork: false,
        );
        final receiverCtrl = LanSyncController(
          localLibrary: receiverLib,
          discoveryPort: 0,
          loopbackOnly: true,
        );
        await receiverCtrl.start();
        receiverCtrl.addListener(() {
          if (receiverCtrl.pendingTrackOffers.isNotEmpty) {
            receiverCtrl.respondToAllTrackOffers(true);
          }
        });

        final sender = LanSyncService(
          deviceId: generateSyncDeviceId(),
          displayName: 'Sender',
          platform: 'linux',
          discoveryPort: 0,
          loopbackOnly: true,
        );
        await sender.start();
        addTearDown(sender.stop);

        final ok = await sender.sendTrackToDevice(
          host: '127.0.0.1',
          port: receiverCtrl.tcpPort,
          filePath: sourceFile.path,
          title: 'Other',
          artist: 'Tester',
        );
        expect(ok, isTrue);
        expect(receiverLib.tracks, hasLength(1));
        expect(receiverLib.tracks.single.localPath, endsWith('Other.wav'));

        await receiverLib.rescan(restoreRemoved: false);
        expect(receiverLib.tracks, hasLength(1));

        receiverCtrl.dispose();
        await receiverLib.close();

        final reopened = await LocalLibraryController.open(
          databasePath: receiverDb,
          defaultFolders: const [],
          readMetadata: (path) async => AudioMetadata(
            title: path.split('/').last,
            artist: 'Tester',
            album: '',
            duration: const Duration(seconds: 5),
          ),
          remoteArtworkNetwork: false,
        );
        addTearDown(reopened.close);
        await reopened.rescan(restoreRemoved: false);
        expect(reopened.tracks, hasLength(1));
      },
    );

    test(
      'concurrent drops with the same filename both succeed with distinct files',
      () async {
        final dir = await Directory.systemTemp.createTemp('sone_drop_conc_');
        final recvDir = Directory('${dir.path}/received')..createSync();
        addTearDown(() async {
          if (dir.existsSync()) await dir.delete(recursive: true);
        });

        final bytesA = List<int>.generate(65536, (i) => (i * 3 + 1) % 251);
        final bytesB = List<int>.generate(65536, (i) => (i * 7 + 5) % 251);
        final fileA = File('${dir.path}/a/Song.wav')
          ..createSync(recursive: true)
          ..writeAsBytesSync(bytesA);
        final fileB = File('${dir.path}/b/Song.wav')
          ..createSync(recursive: true)
          ..writeAsBytesSync(bytesB);

        final receiver = LanSyncService(
          deviceId: generateSyncDeviceId(),
          displayName: 'Receiver',
          platform: 'linux',
          discoveryPort: 0,
          loopbackOnly: true,
        );
        receiver.receiveDirectoryProvider = () async => recvDir;
        final offers = <Completer<bool>>[];
        receiver.onIncomingTrackOffer = (_) {
          final c = Completer<bool>();
          offers.add(c);
          if (offers.length == 2) {
            for (final offer in offers) {
              offer.complete(true);
            }
          }
          return c.future;
        };

        final sender1 = LanSyncService(
          deviceId: generateSyncDeviceId(),
          displayName: 'Sender 1',
          platform: 'linux',
          discoveryPort: 0,
          loopbackOnly: true,
        );
        final sender2 = LanSyncService(
          deviceId: generateSyncDeviceId(),
          displayName: 'Sender 2',
          platform: 'linux',
          discoveryPort: 0,
          loopbackOnly: true,
        );
        await receiver.start();
        await sender1.start();
        await sender2.start();
        addTearDown(receiver.stop);
        addTearDown(sender1.stop);
        addTearDown(sender2.stop);

        final results = await Future.wait([
          sender1.sendTrackToDevice(
            host: '127.0.0.1',
            port: receiver.tcpPort,
            filePath: fileA.path,
            title: 'Song A',
            artist: '',
          ),
          sender2.sendTrackToDevice(
            host: '127.0.0.1',
            port: receiver.tcpPort,
            filePath: fileB.path,
            title: 'Song B',
            artist: '',
          ),
        ]);
        expect(results, [true, true]);
        final savedFiles = recvDir.listSync().whereType<File>().toList();
        expect(savedFiles, hasLength(2));
        final contents = savedFiles.map((f) => f.readAsBytesSync()).toList();
        expect(contents, containsAll([bytesA, bytesB]));
      },
    );

    test(
      'rapid stop -> start cycles always leave endpoint reachable',
      () async {
        final service = LanSyncService(
          deviceId: generateSyncDeviceId(),
          displayName: 'Cycler',
          platform: 'linux',
          discoveryPort: 0,
          loopbackOnly: true,
        );
        final prober = LanSyncService(
          deviceId: generateSyncDeviceId(),
          displayName: 'Prober',
          platform: 'linux',
          discoveryPort: 0,
          loopbackOnly: true,
        );
        await prober.start();
        addTearDown(service.stop);
        addTearDown(prober.stop);

        for (var i = 0; i < 12; i++) {
          await service.start();
          await service.stop();
          await service.start();
          expect(service.isRunning, isTrue);
          final info = await prober.probePeer('127.0.0.1', service.tcpPort);
          expect(info.deviceId, service.deviceId);
          await service.stop();
        }
      },
    );

    test(
      'pushMediaDelta failure sets error and clears lastStatus and in-flight flag',
      () async {
        final dir = await Directory.systemTemp.createTemp('sone_media_err_');
        addTearDown(() async {
          if (dir.existsSync()) await dir.delete(recursive: true);
        });
        final lib = await LocalLibraryController.open(
          databasePath: '${dir.path}/local.sqlite',
          defaultFolders: const [],
          remoteArtworkNetwork: false,
        );
        addTearDown(lib.close);
        final ctrl = LanSyncController(
          localLibrary: lib,
          discoveryPort: 0,
          loopbackOnly: true,
        );
        addTearDown(ctrl.dispose);

        // Bind and immediately close a port so connecting fails cleanly.
        final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final deadPort = probe.port;
        await probe.close();

        const peer = SyncPeer(
          deviceId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
          displayName: 'Unreachable Peer',
          platform: 'linux',
          lastHost: '127.0.0.1',
          lastPort: 0,
          peerKeyBase64: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
          syncEnabled: true,
          pairedAt: 1,
          lastSeenAt: 1,
        );
        lib.upsertSyncPeer(peer.copyWith(lastPort: deadPort));

        await expectLater(
          ctrl.pushMediaDelta(peer.deviceId),
          throwsA(isA<LanSyncException>()),
        );
        expect(ctrl.isMediaSyncingPeer(peer.deviceId), isFalse);
        expect(ctrl.error, isNotNull);
        expect(ctrl.lastStatus, isNull);
      },
    );

    test(
      'live sync automatically pushes an externally imported track from a different folder',
      () async {
        final dir = await Directory.systemTemp.createTemp('sone_live_media_');
        addTearDown(() async {
          if (dir.existsSync()) await dir.delete(recursive: true);
        });
        Future<AudioMetadata> readMeta(String path) async => AudioMetadata(
          title: 'Downloaded Song',
          artist: 'Downloaded Artist',
          album: '',
          duration: const Duration(minutes: 3),
        );
        final libA = await LocalLibraryController.open(
          databasePath: '${dir.path}/a/local.sqlite',
          defaultFolders: const [],
          readMetadata: readMeta,
          remoteArtworkNetwork: false,
        );
        final libB = await LocalLibraryController.open(
          databasePath: '${dir.path}/b/local.sqlite',
          defaultFolders: const [],
          readMetadata: readMeta,
          remoteArtworkNetwork: false,
        );
        addTearDown(libA.close);
        addTearDown(libB.close);

        // Pre-existing library content must not be re-sent by live sync.
        final existingDir = Directory('${dir.path}/existing')
          ..createSync(recursive: true);
        final existing = File('${existingDir.path}/Existing Song.m4a')
          ..writeAsBytesSync(
            List<int>.generate(2048, (i) => (i * 13 + 3) % 251),
          );
        await libA.importExternalTrack(
          existing.path,
          folderPath: existingDir.path,
          folderLabel: 'Existing',
          fallbackTitle: 'Existing Song',
          fallbackArtist: 'Existing Artist',
        );

        final ctrlA = await _pairLoopbackLibraries(libA, libB);

        // Mimic yt-dlp saving into a user-visible folder on device A.
        final downloadsDir = Directory('${dir.path}/a_music/Sone Downloads')
          ..createSync(recursive: true);
        final downloaded =
            File('${downloadsDir.path}/Downloaded Artist - Downloaded Song.m4a')
              ..writeAsBytesSync(
                List<int>.generate(2048, (i) => (i * 7 + 11) % 251),
              );
        final imported = await libA.importExternalTrack(
          downloaded.path,
          folderPath: downloadsDir.path,
          folderLabel: 'Sone Downloads',
          fallbackTitle: 'Downloaded Song',
          fallbackArtist: 'Downloaded Artist',
        );
        expect(imported, isNotNull);

        await _waitForSync(
          'the downloaded track',
          () => libB.tracks.isNotEmpty,
        );
        expect(libB.tracks, hasLength(1));
        expect(libB.tracks.single.title, 'Downloaded Song');
        expect(libB.tracks.single.artist, 'Downloaded Artist');
        expect(libB.tracks.single.localPath, isNot(downloaded.path));
        final peerId = libB.syncDeviceId;
        await _waitForSync(
          'the downloaded track acknowledgement',
          () =>
              libA.pendingSyncMediaForPeer(peerId).isEmpty &&
              !ctrlA.isMediaSyncingPeer(peerId),
        );
        expect(
          libB.tracks.map((t) => t.title),
          isNot(contains('Existing Song')),
        );

        // Manual full media sync still repairs the older pre-existing file.
        await ctrlA.pushMediaDelta(peerId);
        await _waitForSync(
          'the pre-existing track',
          () =>
              libB.tracks.length == 2 &&
              libA.libraryMediaDigest == libB.libraryMediaDigest,
        );
      },
    );
  });

  group('Live LAN artwork sync', () {
    late Directory root;
    late LocalLibraryController sender;
    late LocalLibraryController receiver;
    late Uint8List firstCover;
    late Uint8List replacementCover;

    setUp(() async {
      root = Directory.systemTemp.createTempSync('sone_live_artwork_');
      addTearDown(() => root.deleteSync(recursive: true));

      LocalLibraryController open(String side) {
        final library = LocalLibraryController.openSync(
          databasePath: '${root.path}/$side/local.sqlite',
          defaultFolders: const [],
          readMetadata: (_) async => const AudioMetadata(
            title: '',
            artist: '',
            album: '',
            duration: Duration.zero,
          ),
          remoteArtworkNetwork: false,
        );
        addTearDown(library.close);
        return library;
      }

      sender = open('sender');
      receiver = open('receiver');
      firstCover = await _coverPng(1);
      replacementCover = await _coverPng(2);
    });

    File audio(String path, int seed) => File('${root.path}/$path')
      ..createSync(recursive: true)
      ..writeAsBytesSync(List.generate(2048, (i) => (i * seed + 3) % 251));

    Future<void> importTrack(
      LocalLibraryController library,
      File file, {
      required String title,
      required String artist,
    }) async {
      final track = await library.importExternalTrack(
        file.path,
        folderPath: file.parent.path,
        fallbackTitle: title,
        fallbackArtist: artist,
      );
      expect(track, isNotNull);
    }

    Future<void> expectArtwork(
      String path,
      Uint8List? expected, {
      required String title,
      required String artist,
      required String description,
      Duration timeout = const Duration(seconds: 8),
    }) => _waitForSync(description, () async {
      final track = receiver.trackForPath(path);
      return track?.title == title &&
          track?.artist == artist &&
          listEquals(await receiver.readCustomArtwork(path), expected);
    }, timeout: timeout);

    test('assigns, replaces and clears a cover on an existing track', () async {
      final source = audio('sender/music/Source.mp3', 7);
      final match = source.copySync('${root.path}/receiver/Local copy.mp3');
      final unrelated = audio('receiver/Unrelated.mp3', 11);
      await importTrack(sender, source, title: 'Song', artist: 'Artist');
      await importTrack(receiver, match, title: 'Song', artist: 'Artist');
      await importTrack(
        receiver,
        unrelated,
        title: 'Unrelated',
        artist: 'Local artist',
      );
      receiver.setFavorite(unrelated.path, true);
      final playlist = receiver.createPlaylist(
        'Phone playlist',
        initialTrackKey: unrelated.path,
      )!;
      await _pairLoopbackLibraries(sender, receiver);

      expect(await receiver.readCustomArtwork(match.path), isNull);
      await sender.updateTrackMetadata(
        path: source.path,
        title: 'Song',
        artist: 'Artist',
        artworkBytes: firstCover,
      );
      await expectArtwork(
        match.path,
        firstCover,
        title: 'Song',
        artist: 'Artist',
        description: 'the first cover on the existing track',
      );

      await receiver.updateTrackMetadata(
        path: match.path,
        title: 'Phone title',
        artist: 'Phone artist',
      );
      await _waitForSync('the phone text edit on the sender', () {
        final track = sender.trackForPath(source.path);
        return track?.title == 'Phone title' && track?.artist == 'Phone artist';
      });
      expect(await receiver.readCustomArtwork(match.path), firstCover);

      await sender.updateTrackMetadata(
        path: source.path,
        title: 'Phone title',
        artist: 'Phone artist',
        artworkBytes: replacementCover,
      );
      await expectArtwork(
        match.path,
        replacementCover,
        title: 'Phone title',
        artist: 'Phone artist',
        description: 'the replacement cover on the existing track',
      );

      await sender.updateTrackMetadata(
        path: source.path,
        title: 'Phone title',
        artist: 'Phone artist',
        clearArtwork: true,
      );
      await expectArtwork(
        match.path,
        null,
        title: 'Phone title',
        artist: 'Phone artist',
        description: 'the cleared cover on the existing track',
      );
      expect(
        receiver.tracks.map((track) => track.localPath),
        unorderedEquals([match.path, unrelated.path]),
      );
      expect(match.readAsBytesSync(), source.readAsBytesSync());
      expect(receiver.trackForPath(unrelated.path)?.title, 'Unrelated');
      expect(receiver.trackForPath(unrelated.path)?.artist, 'Local artist');
      expect(receiver.favoritePaths, [unrelated.path]);
      expect(receiver.userPlaylists.single.id, playlist.id);
      expect(receiver.userPlaylists.single.trackKeys, [unrelated.path]);
    });

    test(
      'delivers rapid cover updates within five seconds of a new import',
      () async {
        await _pairLoopbackLibraries(sender, receiver);
        final source = audio('sender/downloads/New Song.mp3', 13);
        const rapidWindow = Duration(seconds: 5);
        final sinceImport = Stopwatch()..start();
        await importTrack(sender, source, title: 'New Song', artist: 'Artist');
        await _waitForSync(
          'the newly imported track',
          () => receiver.tracks.isNotEmpty,
          timeout: rapidWindow - sinceImport.elapsed,
        );
        final match = receiver.tracks.single.localPath!;
        expect(match, isNot(source.path));
        expect(await receiver.readCustomArtwork(match), isNull);

        await sender.updateTrackMetadata(
          path: source.path,
          title: 'New Song',
          artist: 'Artist',
          artworkBytes: firstCover,
        );
        await sender.updateTrackMetadata(
          path: source.path,
          title: 'Edited title',
          artist: 'Edited artist',
          artworkBytes: replacementCover,
        );
        await expectArtwork(
          match,
          replacementCover,
          title: 'Edited title',
          artist: 'Edited artist',
          description: 'the latest cover and text after import',
          timeout: rapidWindow - sinceImport.elapsed,
        );

        await sender.updateTrackMetadata(
          path: source.path,
          title: 'Edited title',
          artist: 'Edited artist',
          clearArtwork: true,
        );
        await expectArtwork(
          match,
          null,
          title: 'Edited title',
          artist: 'Edited artist',
          description: 'the cleared cover after import',
          timeout: rapidWindow - sinceImport.elapsed,
        );
        expect(receiver.tracks.single.localPath, match);
        expect(sinceImport.elapsed, lessThan(rapidWindow));
      },
    );
  });

  group('Live LAN LRC sidecar sync', () {
    test(
      'replicates local .lrc sidecars on scan and saveSidecarLyrics',
      () async {
        final root = Directory.systemTemp.createTempSync('sone_live_lrc_');
        addTearDown(() => root.deleteSync(recursive: true));

        LocalLibraryController open(String side) {
          final library = LocalLibraryController.openSync(
            databasePath: '${root.path}/$side/local.sqlite',
            defaultFolders: const [],
            readMetadata: (_) async => const AudioMetadata(
              title: 'Lyrics Song',
              artist: 'Lyrics Artist',
              album: '',
              duration: Duration(minutes: 2),
            ),
          );
          addTearDown(library.close);
          return library;
        }

        final sender = open('sender');
        final receiver = open('receiver');
        final musicA = Directory('${root.path}/musicA')..createSync();
        final musicB = Directory('${root.path}/musicB')..createSync();
        final payload = List<int>.generate(512, (i) => (i * 19 + 3) & 0xFF);
        final songA = File('${musicA.path}/song-a.mp3')
          ..writeAsBytesSync(payload);
        final songB = File('${musicB.path}/song-b.mp3')
          ..writeAsBytesSync(payload);
        File(
          '${musicA.path}/song-a.lrc',
        ).writeAsStringSync('[00:01.00]First line\n[00:05.00]Second line\n');

        await sender.addFolder(musicA.path, label: 'Music A');
        await receiver.addFolder(musicB.path, label: 'Music B');
        await sender.rescan();
        await receiver.rescan();
        await _pairLoopbackLibraries(sender, receiver);

        final lrcB = File(sidecarLrcPathFor(songB.path));
        await _waitForSync(
          'receiver to receive synced .lrc sidecar',
          () =>
              lrcB.existsSync() &&
              lrcB.readAsStringSync().contains('First line'),
        );
        final resolved = await receiver.resolveLyrics(
          title: 'Lyrics Song',
          artist: 'Lyrics Artist',
          album: '',
          duration: const Duration(minutes: 2),
          localPath: songB.path,
        );
        expect(resolved.status, LyricsOutcomeStatus.found);
        expect(resolved.lyrics?.source, LyricsSource.sidecar);
        expect(resolved.lyrics?.syncedLines.first.text, 'First line');

        // Updating sidecar via saveSidecarLyrics replicates to the peer.
        expect(
          await sender.saveSidecarLyrics(
            songA.path,
            '[00:02.00]Updated line\n',
          ),
          isTrue,
        );
        await _waitForSync(
          'receiver to receive updated .lrc sidecar',
          () => lrcB.readAsStringSync().contains('Updated line'),
        );

        // Even if disk sidecar is missing (e.g. read-only storage), readSyncedLrc
        // and resolveLyrics still serve the synced LWW sidecar.
        lrcB.deleteSync();
        expect(receiver.readSyncedLrc(songB.path), '[00:02.00]Updated line\n');
        final fallbackResolved = await receiver.resolveLyrics(
          title: 'Lyrics Song',
          artist: 'Lyrics Artist',
          album: '',
          duration: const Duration(minutes: 2),
          localPath: songB.path,
        );
        expect(fallbackResolved.lyrics?.source, LyricsSource.sidecar);
        expect(fallbackResolved.lyrics?.syncedLines.first.text, 'Updated line');
      },
    );

    test(
      'sync repairs transferred tracks with empty artist from peer base tags',
      () async {
        final dir = Directory.systemTemp.createTempSync('sone_norm_base_');
        addTearDown(() => dir.deleteSync(recursive: true));
        LocalLibraryController library(String name) {
          final lib = LocalLibraryController.openSync(
            databasePath: '${dir.path}/$name/local.sqlite',
            defaultFolders: const [],
          );
          addTearDown(lib.close);
          return lib;
        }

        final windows = library('windows');
        final phone = library('phone');
        final receiverDir = await windows.ensureTransferredMusicDirectory();
        final file = File('${receiverDir.path}/Lorn - Midnight.mp3')
          ..writeAsBytesSync(List.generate(2048, (i) => (i * 13) % 251));
        await windows.importExternalTrack(
          file.path,
          folderPath: receiverDir.path,
          isTransferredMedia: true,
          fallbackTitle: 'Lorn - Midnight',
          fallbackArtist: '',
        );

        final original = file.copySync('${dir.path}/phone/Midnight.mp3');
        await phone.importExternalTrack(
          original.path,
          folderPath: original.parent.path,
          fallbackTitle: 'Midnight',
          fallbackArtist: 'Lorn',
        );

        expect(windows.tracks.single.title, 'Lorn - Midnight');
        expect(windows.tracks.single.artist, isEmpty);

        final source = await _startLoopbackSync(phone);
        final receiver = await _startLoopbackSync(windows);
        final repaired = Completer<void>();
        windows.addListener(() {
          if (!repaired.isCompleted &&
              windows.tracks.single.title == 'Midnight' &&
              windows.tracks.single.artist == 'Lorn') {
            repaired.complete();
          }
        });
        await receiver.pairWith(
          await receiver.probeEndpoint('127.0.0.1:${source.tcpPort}'),
        );
        await repaired.future.timeout(const Duration(seconds: 8));
        expect(windows.tracks.single.title, 'Midnight');
        expect(windows.tracks.single.artist, 'Lorn');
        expect(windows.missingTransferMetadata, isEmpty);
      },
    );

    test(
      'pairing backfills legacy local_track_override text edits into op_log for peers',
      () async {
        final dir = Directory.systemTemp.createTempSync('sone_legacy_edit_');
        addTearDown(() => dir.deleteSync(recursive: true));
        LocalLibraryController library(String name) {
          final lib = LocalLibraryController.openSync(
            databasePath: '${dir.path}/$name/local.sqlite',
            defaultFolders: const [],
          );
          addTearDown(lib.close);
          return lib;
        }

        final phone = library('phone');
        final windows = library('windows');

        // Phone received an unversioned one-shot transfer with a manual
        // override (no op_log entry existed yet).
        final mac = library('mac');
        final macDir = Directory('${dir.path}/mac_src')..createSync();
        final macFile = File('${macDir.path}/raw_name.mp3')
          ..writeAsBytesSync(List.generate(2048, (i) => (i * 7) % 251));
        await mac.importExternalTrack(
          macFile.path,
          folderPath: macDir.path,
          fallbackTitle: 'Lorn — Midnight',
          fallbackArtist: '',
        );
        await mac.updateTrackMetadata(
          path: macFile.path,
          title: 'Midnight',
          artist: 'Lorn',
        );
        final bytes = await mac.exportLibrary().expand((c) => c).toList();
        await phone.importLibrary(Stream.value(bytes));
        expect(phone.tracks.single.title, 'Midnight');
        expect(phone.tracks.single.artist, 'Lorn');
        expect(phone.syncEngine.allState(SyncOpKind.trackMeta), isEmpty);

        // Windows has the same audio in transferred_music with merged title.
        final winDir = await windows.ensureTransferredMusicDirectory();
        final winFile = macFile.copySync('${winDir.path}/Lorn — Midnight.mp3');
        await windows.importExternalTrack(
          winFile.path,
          folderPath: winDir.path,
          isTransferredMedia: true,
          fallbackTitle: 'Lorn — Midnight',
          fallbackArtist: '',
        );

        final source = await _startLoopbackSync(phone);
        final receiver = await _startLoopbackSync(windows);
        final updated = Completer<void>();
        windows.addListener(() {
          if (!updated.isCompleted &&
              windows.tracks.single.title == 'Midnight' &&
              windows.tracks.single.artist == 'Lorn') {
            updated.complete();
          }
        });
        await receiver.pairWith(
          await receiver.probeEndpoint('127.0.0.1:${source.tcpPort}'),
        );
        await updated.future.timeout(const Duration(seconds: 8));
        expect(windows.tracks.single.title, 'Midnight');
        expect(windows.tracks.single.artist, 'Lorn');
      },
    );

    test(
      'bidirectional bannerStatus tracks sending and receiving media sync',
      () async {
        final dir = Directory.systemTemp.createTempSync('sone_banner_status_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final senderLib = LocalLibraryController.openSync(
          databasePath: '${dir.path}/sender/local.sqlite',
          defaultFolders: const [],
        );
        final receiverLib = LocalLibraryController.openSync(
          databasePath: '${dir.path}/receiver/local.sqlite',
          defaultFolders: const [],
        );
        addTearDown(senderLib.close);
        addTearDown(receiverLib.close);

        final srcDir = Directory('${dir.path}/music')..createSync();
        final track = File('${srcDir.path}/song.mp3')
          ..writeAsBytesSync(List.generate(4096, (i) => (i * 19) % 251));
        await senderLib.importExternalTrack(
          track.path,
          folderPath: srcDir.path,
          fallbackTitle: 'Song',
          fallbackArtist: 'Artist',
        );

        final sender = await _startLoopbackSync(senderLib);
        final receiver = await _startLoopbackSync(receiverLib);
        await receiver.pairWith(
          await receiver.probeEndpoint('127.0.0.1:${sender.tcpPort}'),
        );
        await _waitForSync(
          'peers paired',
          () =>
              sender.pairedPeers.isNotEmpty && receiver.pairedPeers.isNotEmpty,
        );

        final senderKinds = <LanSyncActivityKind>[];
        final receiverKinds = <LanSyncActivityKind>[];
        sender.addListener(() => senderKinds.add(sender.bannerStatus.kind));
        receiver.addListener(
          () => receiverKinds.add(receiver.bannerStatus.kind),
        );

        await sender.pushMediaDelta(receiver.deviceId);
        await _waitForSync(
          'receiver imported track',
          () => receiverLib.tracks.length == 1,
        );

        expect(senderKinds, contains(LanSyncActivityKind.sendingMedia));
        expect(sender.bannerStatus.kind, LanSyncActivityKind.completed);
        expect(receiverKinds, contains(LanSyncActivityKind.receivingMedia));
        expect(receiver.bannerStatus.kind, LanSyncActivityKind.completed);
      },
    );
  });
}

Future<LanSyncController> _startLoopbackSync(
  LocalLibraryController library,
) async {
  final controller = LanSyncController(
    localLibrary: library,
    discoveryPort: 0,
    loopbackOnly: true,
  );
  controller.addListener(() {
    if (controller.pendingPairing != null) controller.confirmPairing(true);
  });
  addTearDown(controller.dispose);
  addTearDown(controller.stop);
  await controller.start();
  return controller;
}

Future<LanSyncController> _pairLoopbackLibraries(
  LocalLibraryController sender,
  LocalLibraryController receiver,
) async {
  final source = await _startLoopbackSync(sender);
  final target = await _startLoopbackSync(receiver);
  await target.pairWith(
    await target.probeEndpoint('127.0.0.1:${source.tcpPort}'),
  );
  await _waitForSync(
    'both peers to finish pairing',
    () => source.pairedPeers.isNotEmpty && target.pairedPeers.isNotEmpty,
  );
  return source;
}

Future<void> _waitForSync(
  String description,
  FutureOr<bool> Function() condition, {
  Duration timeout = const Duration(seconds: 8),
}) async {
  final elapsed = Stopwatch()..start();
  while (!await condition()) {
    if (elapsed.elapsed >= timeout) fail('Timed out waiting for $description.');
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

Future<Uint8List> _coverPng(int seed) async {
  const size = 16;
  final random = Random(seed);
  final pixels = Uint8List(size * size * 4);
  for (var i = 0; i < pixels.length; i += 4) {
    pixels[i] = random.nextInt(256);
    pixels[i + 1] = random.nextInt(256);
    pixels[i + 2] = random.nextInt(256);
    pixels[i + 3] = 255;
  }
  final decoded = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    pixels,
    size,
    size,
    ui.PixelFormat.rgba8888,
    decoded.complete,
  );
  final image = await decoded.future;
  try {
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    return Uint8List.sublistView(png);
  } finally {
    image.dispose();
  }
}
