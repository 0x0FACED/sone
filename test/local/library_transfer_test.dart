import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/library.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/platform/desktop_share.dart';
import 'package:sone/src/transfer/lan_transfer.dart';

void main() {
  late Directory root;
  setUp(() => root = Directory.systemTemp.createTempSync('sone_transfer_'));
  tearDown(() => root.deleteSync(recursive: true));
  final cover = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAIAAADZF8uwAAABmklEQVQY0wXBy47SUBgA4P9cei8gKZcOGY3E0Yw6a5fO3qVb'
    'X8A3c+UbmGiMGyeROBoGhIIBpnJpej8tnF79PvQlHV8rmuso+s6XFDy9yMJfdrvXfWZeAuTsYLNWSd6+u5pA1J8wq3B0Xqxu'
    'fopR+ScNGy7jfPYtLImcUf9DEryxt/6oIi/H1voVk6JcTMzF104Na5Mfp1slwO3L5ug2nAvqnkaacY4Fzk+ERAZL1urB1nC'
    'gLypa3Me8WZ+lQzd1vxdW7tGVJlP5UWkJf6umIZKsjUhlPF+6pXSzKT7hze/yozTfm/Fny7IvMrufH8tTP7olL15f4ya2'
    'VjGgE35K4HEtOVupltieNUSn4cw8lNHkNF4STO3zXZSXND3CJPV0Ac06g16ww/Oh8KTw0PuHMCLGSCwUsd/dVH4o5FBImp'
    'SJMTeHQldTzH/0MDB9EZFAj+VAhSsftgCUJcoAMsO+r9oieD3SaZV3P3yuqkoQB8SGRBNhUQLS6+yAmLeMaRQgHT8wqnAF'
    'tQCgQYsBKoDLcIaAH6nWknCYTP8Dyqje6s5/+nMAAAAASUVORK5CYII=',
  );

  LocalLibraryController open(
    String side, {
    List<LocalFolder> folders = const [],
  }) => LocalLibraryController.openSync(
    databasePath: '${root.path}/$side/local.sqlite',
    defaultFolders: folders,
  );

  LocalFolder music(String side) {
    final directory = Directory('${root.path}/$side/music')
      ..createSync(recursive: true);
    return LocalFolder(path: directory.path, label: 'Music', addedAtMs: 0);
  }

  Future<LibraryTransferSummary> transferDelta(
    LocalLibraryController sender,
    LocalLibraryController receiver, {
    bool preserveSyncState = false,
    Set<String>? trackPaths,
    Future<void> Function()? beforeImport,
  }) async {
    final outgoing = sender.exportLibraryDelta(trackPaths: trackPaths);
    var head = outgoing.head;
    if (beforeImport != null) {
      final snapshot = await head.toList();
      await beforeImport();
      head = Stream.fromIterable(snapshot);
    }
    final result = await receiver.importLibraryDelta(
      head,
      (request) async => outgoing.tail(Uint8List.fromList(await request())),
      preserveSyncState: preserveSyncState,
    );
    await outgoing.summary;
    return result.summary;
  }

  test(
    'LAN transfer merges edits and ordered references and survives reopen',
    () async {
      final phone = music('phone');
      final desktop = music('desktop');
      final phoneMatch = File('${phone.path}/Renamed on phone.mp3')
        ..writeAsStringSync('same audio');
      final desktopMatch = File('${desktop.path}/Original desktop name.mp3')
        ..writeAsStringSync('same audio');
      final newAudio = File('${phone.path}/New song.mp3')
        ..writeAsStringSync('phone only audio');
      final desktopOnly = File('${desktop.path}/Desktop only.mp3')
        ..writeAsStringSync('desktop only audio');
      final sender = open('phone', folders: [phone]);
      final receiver = open('desktop', folders: [desktop]);
      addTearDown(sender.close);
      addTearDown(receiver.close);
      await sender.rescan();
      await receiver.rescan();
      await sender.updateTrackMetadata(
        path: phoneMatch.path,
        title: 'Phone title',
        artist: 'Phone artist',
        artworkBytes: cover,
      );
      expect(await sender.readCustomArtwork(phoneMatch.path), cover);
      await receiver.updateTrackMetadata(
        path: desktopMatch.path,
        title: 'Desktop title',
        artist: 'Desktop artist',
      );
      receiver.setFavorite(desktopOnly.path, true);
      sender.setFavorite(phoneMatch.path, true);
      final list = sender.createPlaylist(
        'Road',
        initialTrackKey: newAudio.path,
      )!;
      sender.addTracksToPlaylist(list.id, [phoneMatch.path]);
      receiver.createPlaylist(
        'Desktop playlist',
        initialTrackKey: desktopOnly.path,
      );

      Future<void> transfer() async {
        final offer = await LanReceiver.open(
          loopbackOnly: true,
          receive: (stream, isCancelled) async {
            final imported = await receiver.importLibrary(
              stream,
              isCancelled: isCancelled,
            );
            expect(imported.queue, [
              desktopMatch.path,
              endsWith('.mp3'),
              desktopMatch.path,
            ]);
            expect(imported.queue[1], isNot(newAudio.path));
            expect(imported.queueIndex, 1);
            expect(imported.positionMs, 1234);
          },
        );
        try {
          final received = offer.done;
          received.ignore();
          final peer = await LanSender.connect(offer.code, allowLoopback: true);
          try {
            await peer.send(
              sender.exportLibrary(
                queue: [phoneMatch.path, newAudio.path, phoneMatch.path],
                queueIndex: 1,
                positionMs: 1234,
              ),
            );
            await received;
          } finally {
            await peer.close();
          }
        } finally {
          await offer.close();
        }
      }

      await transfer();
      final imported = receiver.tracks
          .singleWhere((track) => track.title == 'New song')
          .localPath!;
      expect(imported, '${root.path}/desktop/transferred_music/New song.mp3');
      expect(File(imported).readAsBytesSync(), newAudio.readAsBytesSync());
      expect(receiver.trackForPath(desktopMatch.path)?.title, 'Phone title');
      expect(receiver.trackForPath(desktopMatch.path)?.artist, 'Phone artist');
      expect(await receiver.readCustomArtwork(desktopMatch.path), cover);
      expect(
        receiver.favoritePaths,
        unorderedEquals([desktopOnly.path, desktopMatch.path]),
      );
      final firstPlaylist = receiver.userPlaylists.singleWhere(
        (item) => item.name == 'Road',
      );
      expect(firstPlaylist.trackKeys, [imported, desktopMatch.path]);

      sender.setFavorite(phoneMatch.path, false);
      sender.renamePlaylist(list.id, 'Long road');
      await sender.updateTrackMetadata(
        path: phoneMatch.path,
        title: 'Second title',
        artist: 'Phone artist',
        clearArtwork: true,
      );
      await transfer();
      await receiver.close();
      final reopened = open('desktop');
      addTearDown(reopened.close);
      await reopened.rescan(restoreRemoved: false);
      expect(
        reopened.tracks.map((track) => track.localPath),
        unorderedEquals([desktopMatch.path, imported, desktopOnly.path]),
      );
      expect(reopened.trackForPath(desktopMatch.path)?.title, 'Second title');
      expect(await reopened.readCustomArtwork(desktopMatch.path), isNull);
      expect(reopened.favoritePaths, [desktopOnly.path]);
      expect(
        reopened.userPlaylists.map((item) => item.name),
        unorderedEquals(['Long road', 'Desktop playlist']),
      );
      expect(
        reopened.userPlaylists
            .singleWhere((item) => item.id == firstPlaylist.id)
            .trackKeys,
        [imported, desktopMatch.path],
      );
      expect(desktopMatch.readAsStringSync(), 'same audio');
    },
  );

  test(
    'incomplete archive cannot publish audio or replace library data',
    () async {
      final phone = music('phone');
      File('${phone.path}/Interrupted.mp3').writeAsStringSync('phone audio');
      final sender = open('phone', folders: [phone]);
      final receiver = open('desktop');
      addTearDown(sender.close);
      addTearDown(receiver.close);
      await sender.rescan();
      receiver.createPlaylist('Keep');
      final exported = await sender
          .exportLibrary()
          .expand((bytes) => bytes)
          .toList();
      await expectLater(
        receiver.importLibrary(
          Stream.value(exported.sublist(0, exported.length - 1)),
        ),
        throwsA(anything),
      );
      expect(receiver.tracks, isEmpty);
      expect(receiver.folders, isEmpty);
      expect(receiver.userPlaylists.single.name, 'Keep');
      final managed = Directory('${root.path}/desktop/transferred_music');
      expect(managed.existsSync() ? managed.listSync() : [], isEmpty);
    },
  );

  test(
    'delta LAN transfer skips already-present audio and custom covers on resync',
    () async {
      final phone = music('phone');
      final track1Bytes = utf8.encode('track one audio bytes ' * 20);
      final track2Bytes = utf8.encode('track two audio bytes ' * 20);
      final track3Bytes = utf8.encode('track three brand new ' * 20);
      final t1 = File('${phone.path}/01.mp3')..writeAsBytesSync(track1Bytes);
      final t2 = File('${phone.path}/02.mp3')..writeAsBytesSync(track2Bytes);

      final sender = open('phone', folders: [phone]);
      final receiver = open('desktop');
      addTearDown(sender.close);
      addTearDown(receiver.close);
      await sender.rescan();

      await sender.updateTrackMetadata(
        path: t1.path,
        title: 'First Title',
        artist: 'Initial Artist',
        artworkBytes: cover,
      );
      sender.setFavorite(t1.path, true);
      final playlist = sender.createPlaylist('Mix', initialTrackKey: t1.path)!;

      Future<
        ({
          int tailBytes,
          LibraryTransferSummary senderSummary,
          LibraryTransferSummary receiverSummary,
          List<LibraryTransferProgress> senderProgress,
          List<LibraryTransferProgress> receiverProgress,
        })
      >
      runDeltaSync() async {
        var tailBytes = 0;
        final senderProgress = <LibraryTransferProgress>[];
        final receiverProgress = <LibraryTransferProgress>[];
        late LibraryTransferSummary receiverSummary;
        late LibraryTransferSummary senderSummary;
        final offer = await LanReceiver.openExchange(
          loopbackOnly: true,
          receive: (head, requestBlobs, isCancelled) async {
            final imported = await receiver.importLibraryDelta(
              head,
              requestBlobs,
              isCancelled: isCancelled,
              onProgress: receiverProgress.add,
            );
            receiverSummary = imported.summary;
          },
        );
        try {
          final done = offer.done;
          done.ignore();
          final peer = await LanSender.connect(offer.code, allowLoopback: true);
          try {
            final export = sender.exportLibraryDelta(
              onProgress: senderProgress.add,
            );
            await peer.sendExchange(
              head: export.head,
              tail: (request) => export.tail(request).map((chunk) {
                tailBytes += chunk.length;
                return chunk;
              }),
            );
            senderSummary = await export.summary;
            await done;
          } finally {
            await peer.close();
          }
        } finally {
          await offer.close();
        }
        return (
          tailBytes: tailBytes,
          senderSummary: senderSummary,
          receiverSummary: receiverSummary,
          senderProgress: senderProgress,
          receiverProgress: receiverProgress,
        );
      }

      // First sync sends both audio files and the custom cover.
      final first = await runDeltaSync();
      expect(
        first.tailBytes,
        track1Bytes.length + track2Bytes.length + cover.length,
      );
      expect(first.receiverSummary.addedTracks, 2);
      expect(first.receiverSummary.updatedTracks, 0);
      expect(first.receiverSummary.transferredFiles, 3);
      expect(first.receiverSummary.skippedFiles, 0);
      expect(first.receiverSummary.updatedPlaylists, 1);
      expect(first.senderSummary.transferredFiles, 3);
      expect(first.senderSummary.skippedFiles, 0);
      expect(
        first.receiverProgress.any(
          (p) =>
              p.phase == LibraryTransferPhase.transferring &&
              p.fraction == 1.0 &&
              p.transferredBytes == first.tailBytes,
        ),
        isTrue,
      );
      expect(receiver.tracks.length, 2);

      // Edit Track 1 metadata + playlist, and add Track 3.
      await sender.updateTrackMetadata(
        path: t1.path,
        title: 'Edited Title',
        artist: 'Updated Artist A, Guest B',
        artworkBytes: cover,
      );
      final t3 = File('${phone.path}/03.mp3')..writeAsBytesSync(track3Bytes);
      await sender.rescan();
      sender.addTracksToPlaylist(playlist.id, [t3.path]);

      // Second sync sends ONLY Track 3's audio bytes, skipping Track 1, Track 2, and cover.
      final second = await runDeltaSync();
      expect(second.tailBytes, track3Bytes.length);
      expect(second.receiverSummary.addedTracks, 1);
      expect(second.receiverSummary.updatedTracks, 1);
      expect(second.receiverSummary.updatedPlaylists, 1);
      expect(second.receiverSummary.transferredFiles, 1);
      expect(second.receiverSummary.skippedFiles, 3);
      expect(second.senderSummary.transferredFiles, 1);
      expect(second.senderSummary.skippedFiles, 3);
      expect(
        second.receiverSummary.changes.map((c) => (c.kind, c.title)),
        containsAll([
          (LibraryTransferChangeKind.updatedTrack, 'Edited Title'),
          (LibraryTransferChangeKind.addedTrack, '03'),
          (LibraryTransferChangeKind.updatedPlaylist, 'Mix'),
        ]),
      );
      expect(receiver.tracks.length, 3);
      final syncedTrack1 = receiver.tracks.singleWhere(
        (track) => track.title == 'Edited Title',
      );
      expect(syncedTrack1.artist, 'Updated Artist A, Guest B');
      expect(await receiver.readCustomArtwork(syncedTrack1.localPath!), cover);
      expect(receiver.userPlaylists.single.trackKeys.length, 2);

      // Third sync with only a metadata edit on Track 2 sends 0 blob bytes.
      await sender.updateTrackMetadata(
        path: t2.path,
        title: 'Second Edited',
        artist: 'New Artist Two',
      );
      final third = await runDeltaSync();
      expect(third.tailBytes, 0);
      expect(third.receiverSummary.addedTracks, 0);
      expect(third.receiverSummary.updatedTracks, 1);
      expect(third.receiverSummary.updatedPlaylists, 0);
      expect(third.receiverSummary.skippedFiles, 4);
      expect(
        receiver.tracks
            .singleWhere((track) => track.title == 'Second Edited')
            .artist,
        'New Artist Two',
      );
    },
  );

  test(
    'a delayed live media snapshot cannot revive a cleared cover after a text edit',
    () async {
      final fromFolder = music('sender');
      final toFolder = music('receiver');
      final source = File('${fromFolder.path}/Source.mp3')
        ..writeAsStringSync('shared audio payload ' * 60);
      final match = source.copySync('${toFolder.path}/Local copy.mp3');
      final sender = open('sender', folders: [fromFolder]);
      final receiver = open('receiver', folders: [toFolder]);
      addTearDown(sender.close);
      addTearDown(receiver.close);
      await sender.rescan();
      await receiver.rescan();

      await sender.updateTrackMetadata(
        path: source.path,
        title: 'Original title',
        artist: 'Original artist',
        artworkBytes: cover,
      );
      receiver.syncEngine.applyRemoteOps(
        sender.syncEngine.missingOpsFor(receiver.syncEngine.versionVector),
      );
      await transferDelta(sender, receiver, preserveSyncState: true);
      expect(await receiver.readCustomArtwork(match.path), cover);

      await transferDelta(
        sender,
        receiver,
        preserveSyncState: true,
        beforeImport: () async {
          // The old manifest has already been sent; leave its blob available.
          await receiver.updateTrackMetadata(
            path: match.path,
            title: 'Original title',
            artist: 'Original artist',
            clearArtwork: true,
          );
          await receiver.updateTrackMetadata(
            path: match.path,
            title: 'New title',
            artist: 'New artist',
          );
          expect(await receiver.readCustomArtwork(match.path), isNull);
        },
      );

      expect(await receiver.readCustomArtwork(match.path), isNull);
      expect(receiver.trackForPath(match.path)?.title, 'New title');
      expect(receiver.trackForPath(match.path)?.artist, 'New artist');
    },
  );

  test(
    'live delta repairs only registered, unedited legacy transfers',
    () async {
      final legacyFolder = music('legacy');
      final cleanFolder = music('clean');
      final ordinaryFolder = music('receiver');
      final legacyTitles = [
        for (var i = 0; i < 4; i++) 'sone-transfer-Sample-${108 + i}',
      ];
      final cleanTitles = [
        'Original',
        'Second Song',
        'Third Song',
        'Fourth Song',
      ];
      final cleanFiles = <File>[];
      for (var i = 0; i < legacyTitles.length; i++) {
        final bytes = utf8.encode('different audio payload $i ' * 60);
        File(
          '${legacyFolder.path}/${legacyTitles[i]}.mp3',
        ).writeAsBytesSync(bytes);
        cleanFiles.add(
          File('${cleanFolder.path}/${cleanTitles[i]}.mp3')
            ..writeAsBytesSync(bytes),
        );
        if (i == 3) {
          File(
            '${ordinaryFolder.path}/${legacyTitles[i]}.mp3',
          ).writeAsBytesSync(bytes);
        }
      }

      final legacy = open('legacy', folders: [legacyFolder]);
      final clean = open('clean', folders: [cleanFolder]);
      final receiver = open('receiver', folders: [ordinaryFolder]);
      addTearDown(legacy.close);
      addTearDown(clean.close);
      addTearDown(receiver.close);
      await legacy.rescan();
      await clean.rescan();
      await receiver.rescan();
      await transferDelta(legacy, receiver, preserveSyncState: true);
      final paths = [
        for (final title in legacyTitles)
          receiver.tracks
              .singleWhere((track) => track.title == title)
              .localPath!,
      ];
      expect(receiver.isTransferredFolder(File(paths[0]).parent.path), isTrue);
      expect(paths[3], startsWith(ordinaryFolder.path));

      await clean.updateTrackMetadata(
        path: cleanFiles[0].path,
        title: 'Sender’s Edit',
        artist: 'Sender Artist',
      );
      await clean.updateTrackMetadata(
        path: cleanFiles[1].path,
        title: legacyTitles[1],
        artist: 'Ignore This Artist',
      );
      await receiver.updateTrackMetadata(
        path: paths[2],
        title: 'Local Edit',
        artist: 'Local Artist',
      );
      receiver.setFavorite(paths[0], true);
      final playlist = receiver.createPlaylist(
        'Keep',
        initialTrackKey: paths[0],
      )!;
      final vector = receiver.syncEngine.versionVector;

      final result = await transferDelta(
        clean,
        receiver,
        preserveSyncState: true,
        trackPaths: cleanFiles.map((file) => file.path).toSet(),
      );
      expect(result.transferredFiles, 0);
      expect(result.updatedTracks, 2);
      expect(
        result.changes.map((change) => change.title),
        unorderedEquals(['Sender’s Edit', 'Second Song']),
      );
      expect(receiver.trackForPath(paths[0])?.title, 'Sender’s Edit');
      expect(receiver.trackForPath(paths[0])?.artist, 'Sender Artist');
      expect(receiver.trackForPath(paths[1])?.title, 'Second Song');
      expect(receiver.trackForPath(paths[1])?.artist, isEmpty);
      expect(receiver.trackForPath(paths[2])?.title, 'Local Edit');
      expect(receiver.trackForPath(paths[2])?.artist, 'Local Artist');
      expect(receiver.trackForPath(paths[3])?.title, legacyTitles[3]);
      expect(receiver.favoritePaths, contains(paths[0]));
      expect(receiver.userPlaylists.single.id, playlist.id);
      expect(receiver.userPlaylists.single.trackKeys, [paths[0]]);
      expect(receiver.syncEngine.versionVector, vector);

      // Export hashes the bytes again after an mtime change. The fallback name
      // from those same untagged bytes must not undo the repair on another peer.
      final repairedFile = File(paths[0]);
      repairedFile.setLastModifiedSync(
        repairedFile.lastModifiedSync().add(const Duration(minutes: 1)),
      );
      final downstream = open('downstream');
      addTearDown(downstream.close);
      await transferDelta(
        receiver,
        downstream,
        preserveSyncState: true,
        trackPaths: {paths[0]},
      );
      expect(downstream.tracks.single.title, 'Sender’s Edit');
      expect(downstream.tracks.single.artist, 'Sender Artist');

      // Replacing the audio invalidates the catalog-only title and artist.
      repairedFile.writeAsStringSync('replacement audio bytes ' * 60);
      final replacement = await transferDelta(
        receiver,
        downstream,
        preserveSyncState: true,
        trackPaths: {paths[0]},
      );
      expect(replacement.addedTracks, 1);
      expect(
        downstream.tracks.map((track) => track.title),
        unorderedEquals(['Sender’s Edit', legacyTitles[0]]),
      );
    },
  );

  test(
    'explicit transfer does not replace good titles with legacy filenames',
    () async {
      final first = music('first');
      final second = music('second');
      final from = File('${first.path}/sone-transfer-Sample-108.mp3')
        ..writeAsStringSync('same audio');
      final to = File('${second.path}/Good Title.mp3')
        ..writeAsBytesSync(from.readAsBytesSync());
      final sender = open('first', folders: [first]);
      final receiver = open('second', folders: [second]);
      addTearDown(sender.close);
      addTearDown(receiver.close);
      await sender.rescan();
      await receiver.rescan();
      sender.setFavorite(from.path, true);

      final summary = await transferDelta(sender, receiver);

      expect(summary.transferredFiles, 0);
      expect(receiver.trackForPath(to.path)?.title, 'Good Title');
      expect(receiver.favoritePaths, contains(to.path));
    },
  );

  test(
    'reverse transfer exports desktop edits and playlists back into second device transferred_music',
    () async {
      final desktopFolder = music('desktop_src');
      final phoneFolder = music('phone_dst');
      final sharedFile = File('${desktopFolder.path}/Shared.mp3')
        ..writeAsStringSync('shared bytes');
      final desktopNewFile = File('${desktopFolder.path}/Desktop New.mp3')
        ..writeAsStringSync('desktop new bytes');
      final phoneExistingFile = File('${phoneFolder.path}/Original.mp3')
        ..writeAsStringSync('shared bytes');
      final phoneOnlyFile = File('${phoneFolder.path}/Phone Only.mp3')
        ..writeAsStringSync('phone only bytes');

      final desktop = open('desktop_src', folders: [desktopFolder]);
      final phone = open('phone_dst', folders: [phoneFolder]);
      addTearDown(desktop.close);
      addTearDown(phone.close);
      await desktop.rescan();
      await phone.rescan();

      await desktop.updateTrackMetadata(
        path: sharedFile.path,
        title: 'Desktop Retitled',
        artist: 'Desktop Artist',
      );
      desktop.setFavorite(desktopNewFile.path, true);
      final playlist = desktop.createPlaylist(
        'To Phone',
        initialTrackKey: sharedFile.path,
      )!;
      desktop.addTracksToPlaylist(playlist.id, [desktopNewFile.path]);

      final receiver = await LanReceiver.openExchange(
        loopbackOnly: true,
        receive: (head, requestBlobs, isCancelled) async {
          await phone.importLibraryDelta(
            head,
            requestBlobs,
            isCancelled: isCancelled,
          );
        },
      );
      final sender = await LanSender.connect(
        receiver.code,
        allowLoopback: true,
      );
      final export = desktop.exportLibraryDelta();
      await sender.sendExchange(head: export.head, tail: export.tail);
      final senderSummary = await export.summary;
      await receiver.done;
      await sender.close();
      await receiver.close();

      expect(senderSummary.received, isFalse);
      expect(senderSummary.transferredFiles, 1); // Only desktopNewFile
      expect(
        senderSummary.skippedFiles,
        1,
      ); // sharedFile matched phoneExistingFile

      final importedTrack = phone.tracks.singleWhere(
        (t) => t.title == 'Desktop New',
      );
      expect(
        importedTrack.localPath,
        startsWith('${root.path}/phone_dst/transferred_music/'),
      );
      expect(phone.favoritePaths, contains(importedTrack.localPath));

      final matchedOnPhone = phone.tracks.singleWhere(
        (t) => t.localPath == phoneExistingFile.path,
      );
      expect(matchedOnPhone.title, 'Desktop Retitled');
      expect(matchedOnPhone.artist, 'Desktop Artist');

      expect(
        phone.tracks.any((t) => t.localPath == phoneOnlyFile.path),
        isTrue,
      );
      expect(phone.userPlaylists.single.name, 'To Phone');
      expect(phone.userPlaylists.single.trackKeys.length, 2);
    },
  );

  test(
    'delta LAN transfer reuses existing local audio and artwork bytes without re-downloading duplicates',
    () async {
      final phone = music('dup_phone');
      final desktop = music('dup_desktop');
      final sharedBytes = utf8.encode('duplicate audio payload ' * 30);
      final phoneOriginal = File('${phone.path}/Song.mp3')
        ..writeAsBytesSync(sharedBytes);
      final phoneCopy = File('${phone.path}/Song (1).mp3')
        ..writeAsBytesSync(sharedBytes);
      final desktopOriginal = File('${desktop.path}/Song.mp3')
        ..writeAsBytesSync(sharedBytes);
      final desktopOther = File('${desktop.path}/Other.mp3')
        ..writeAsBytesSync(utf8.encode('other audio payload ' * 30));
      final sender = open('dup_phone', folders: [phone]);
      final receiver = open('dup_desktop', folders: [desktop]);
      addTearDown(sender.close);
      addTearDown(receiver.close);
      await sender.rescan();
      await receiver.rescan();

      await sender.updateTrackMetadata(
        path: phoneOriginal.path,
        title: 'Song',
        artist: 'Artist',
        artworkBytes: cover,
      );
      await sender.updateTrackMetadata(
        path: phoneCopy.path,
        title: 'Song (1)',
        artist: 'Artist',
        artworkBytes: cover,
      );
      await receiver.updateTrackMetadata(
        path: desktopOther.path,
        title: 'Other',
        artist: 'Artist',
        artworkBytes: cover,
      );

      var tailBytes = 0;
      late LibraryTransferSummary senderSummary;
      late LibraryTransferSummary receiverSummary;
      final offer = await LanReceiver.openExchange(
        loopbackOnly: true,
        receive: (head, requestBlobs, isCancelled) async {
          final imported = await receiver.importLibraryDelta(
            head,
            requestBlobs,
            isCancelled: isCancelled,
          );
          receiverSummary = imported.summary;
        },
      );
      try {
        final done = offer.done;
        done.ignore();
        final peer = await LanSender.connect(offer.code, allowLoopback: true);
        try {
          final export = sender.exportLibraryDelta();
          await peer.sendExchange(
            head: export.head,
            tail: (request) => export.tail(request).map((chunk) {
              tailBytes += chunk.length;
              return chunk;
            }),
          );
          senderSummary = await export.summary;
          await done;
        } finally {
          await peer.close();
        }
      } finally {
        await offer.close();
      }

      expect(tailBytes, 0);
      expect(senderSummary.transferredFiles, 0);
      expect(senderSummary.skippedFiles, 2);
      expect(receiverSummary.transferredFiles, 0);
      expect(receiverSummary.skippedFiles, 2);
      expect(await receiver.readCustomArtwork(desktopOriginal.path), cover);
    },
  );

  test(
    'delta LAN transfer waits for active scan before matching local files',
    () async {
      final phone = music('scan_phone');
      final desktop = music('scan_desktop');
      final sharedBytes = utf8.encode('scan race audio payload ' * 25);
      File('${phone.path}/Track.mp3').writeAsBytesSync(sharedBytes);
      File('${desktop.path}/Track.mp3').writeAsBytesSync(sharedBytes);

      final sender = open('scan_phone', folders: [phone]);
      final receiver = open('scan_desktop', folders: [desktop]);
      addTearDown(sender.close);
      addTearDown(receiver.close);
      await sender.rescan();

      // Trigger receiver rescan without awaiting it before starting transfer.
      final pendingScan = receiver.rescan(restoreRemoved: false);
      var tailBytes = 0;
      late LibraryTransferSummary receiverSummary;
      final offer = await LanReceiver.openExchange(
        loopbackOnly: true,
        receive: (head, requestBlobs, isCancelled) async {
          final imported = await receiver.importLibraryDelta(
            head,
            requestBlobs,
            isCancelled: isCancelled,
          );
          receiverSummary = imported.summary;
        },
      );
      try {
        final done = offer.done;
        done.ignore();
        final peer = await LanSender.connect(offer.code, allowLoopback: true);
        try {
          final export = sender.exportLibraryDelta();
          await peer.sendExchange(
            head: export.head,
            tail: (request) => export.tail(request).map((chunk) {
              tailBytes += chunk.length;
              return chunk;
            }),
          );
          await export.summary;
          await done;
        } finally {
          await peer.close();
        }
      } finally {
        await offer.close();
      }
      await pendingScan;

      expect(tailBytes, 0);
      expect(receiverSummary.transferredFiles, 0);
      expect(receiverSummary.skippedFiles, 1);
      expect(receiver.tracks, hasLength(1));
    },
  );

  test(
    'delta LAN transfer omits hidden duplicates, remaps references, and matches by audio_sig across differing tags',
    () async {
      final phone = music('sig_phone');
      final desktop = music('sig_desktop');

      List<int> id3Mp3(String title, String artist, List<int> payload) {
        final body = <int>[
          // TIT2 frame
          ...ascii.encode('TIT2'),
          0, 0, 0, title.length + 1,
          0, 0,
          3, ...utf8.encode(title),
          // TPE1 frame
          ...ascii.encode('TPE1'),
          0, 0, 0, artist.length + 1,
          0, 0,
          3, ...utf8.encode(artist),
        ];
        final s = body.length;
        return [
          ...ascii.encode('ID3'),
          4,
          0,
          0,
          (s >> 21) & 0x7f,
          (s >> 14) & 0x7f,
          (s >> 7) & 0x7f,
          s & 0x7f,
          ...body,
          ...payload,
        ];
      }

      final audioPayload = List<int>.generate(1024, (i) => (i * 13 + 7) % 251);
      // Same audio payload, different ID3 tags (e.g. yt-dlp vs Telegram).
      final phoneTrack = File('${phone.path}/Track.mp3')
        ..writeAsBytesSync(id3Mp3('Phone Tag', 'Artist', audioPayload));
      final desktopTrack = File('${desktop.path}/Track.mp3')
        ..writeAsBytesSync(id3Mp3('Desktop Clean', 'Artist', audioPayload));

      // Auto-hidden exact duplicate on phone.
      final hiddenVoiceA = File('${phone.path}/audio.mp3')
        ..writeAsBytesSync(utf8.encode('voice note payload ' * 30));
      final hiddenVoiceB = File('${phone.path}/audio (1).mp3')
        ..writeAsBytesSync(utf8.encode('voice note payload ' * 30));

      // Manually hidden low-quality copy on phone.
      final keptHq = File('${phone.path}/Song_hq.mp3')
        ..writeAsBytesSync(
          id3Mp3(
            'Song',
            'Artist',
            List<int>.generate(2048, (i) => (i * 3) % 251),
          ),
        );
      File('${phone.path}/Song.mp3').writeAsBytesSync(
        id3Mp3(
          'Song',
          'Artist',
          List<int>.generate(1024, (i) => (i * 5) % 251),
        ),
      );

      final sender = open('sig_phone', folders: [phone]);
      final receiver = open('sig_desktop', folders: [desktop]);
      addTearDown(sender.close);
      addTearDown(receiver.close);
      await sender.rescan();
      await receiver.rescan();

      // Hide hiddenLq manually, keeping keptHq.
      final group = sender.pendingDuplicateGroups.single;
      sender.keepOnlyDuplicateCandidate(group, keptHq.path);

      // Reference the hidden copy in a playlist & favorite to verify remapping.
      sender.setFavorite(hiddenVoiceB.path, true);
      sender.setFavorite(phoneTrack.path, true);
      final pl = sender.createPlaylist(
        'Mix',
        initialTrackKey: hiddenVoiceB.path,
      )!;
      sender.addTracksToPlaylist(pl.id, [phoneTrack.path, keptHq.path]);

      var tailBytes = 0;
      late LibraryTransferSummary senderSummary;
      late LibraryTransferSummary receiverSummary;
      final offer = await LanReceiver.openExchange(
        loopbackOnly: true,
        receive: (head, requestBlobs, isCancelled) async {
          final imported = await receiver.importLibraryDelta(
            head,
            requestBlobs,
            isCancelled: isCancelled,
          );
          receiverSummary = imported.summary;
        },
      );
      try {
        final done = offer.done;
        done.ignore();
        final peer = await LanSender.connect(offer.code, allowLoopback: true);
        try {
          final export = sender.exportLibraryDelta();
          await peer.sendExchange(
            head: export.head,
            tail: (request) => export.tail(request).map((chunk) {
              tailBytes += chunk.length;
              return chunk;
            }),
          );
          senderSummary = await export.summary;
          await done;
        } finally {
          await peer.close();
        }
      } finally {
        await offer.close();
      }

      // Only the 2 phone-only visible tracks (hiddenVoiceA and keptHq) should transfer;
      // phoneTrack matches desktopTrack by audio_sig (0 bytes), and hiddenVoiceB + hiddenLq are omitted.
      expect(tailBytes, hiddenVoiceA.lengthSync() + keptHq.lengthSync());
      expect(senderSummary.totalTracks, 3);
      expect(senderSummary.transferredFiles, 2);
      expect(senderSummary.skippedFiles, 1);
      expect(receiverSummary.addedTracks, 2);
      expect(receiver.tracks, hasLength(3));
      // Receiver's clean tag on desktopTrack is preserved when sender has no override.
      expect(receiver.trackForPath(desktopTrack.path)?.title, 'Desktop Clean');
      expect(receiver.favoritePaths, containsAll([desktopTrack.path]));
      expect(receiver.favoritePaths, hasLength(2));
      expect(receiver.userPlaylists.single.trackKeys, hasLength(3));
    },
  );

  test(
    'readable transferred filenames handle sanitization, collisions, and legacy share staging',
    () async {
      expect(
        buildReadableAudioFileName(
          extension: '.MP3',
          title: 'Title: Part/1?',
          artist: 'Artist*Name',
        ),
        'Artist_Name - Title_ Part_1_.mp3',
      );
      expect(
        buildReadableAudioFileName(extension: '.mp3', title: 'CON'),
        'CON_.mp3',
      );

      final folderA = Directory('${root.path}/phone_a')..createSync();
      final folderB = Directory('${root.path}/phone_b')..createSync();
      File(
        '${folderA.path}/Track.mp3',
      ).writeAsBytesSync(utf8.encode('first version audio ' * 25));
      File(
        '${folderB.path}/Track.mp3',
      ).writeAsBytesSync(utf8.encode('second version audio ' * 25));
      final sender = open(
        'col_phone',
        folders: [
          LocalFolder(path: folderA.path, label: 'A', addedAtMs: 0),
          LocalFolder(path: folderB.path, label: 'B', addedAtMs: 1),
        ],
      );
      final receiver = open('col_desktop');
      addTearDown(sender.close);
      addTearDown(receiver.close);
      await sender.rescan();
      await sender.updateTrackMetadata(
        path: '${folderA.path}/Track.mp3',
        title: 'Same Name',
        artist: 'Artist',
      );
      await sender.updateTrackMetadata(
        path: '${folderB.path}/Track.mp3',
        title: 'Same Name',
        artist: 'Artist',
      );
      // Keep both distinct audio tracks visible.
      sender.keepDuplicateGroup(sender.pendingDuplicateGroups.single);

      final offer = await LanReceiver.openExchange(
        loopbackOnly: true,
        receive: (head, requestBlobs, isCancelled) async {
          await receiver.importLibraryDelta(
            head,
            requestBlobs,
            isCancelled: isCancelled,
          );
        },
      );
      final done = offer.done;
      done.ignore();
      final peer = await LanSender.connect(offer.code, allowLoopback: true);
      final export = sender.exportLibraryDelta();
      await peer.sendExchange(head: export.head, tail: export.tail);
      await done;
      await peer.close();
      await offer.close();

      final names =
          receiver.tracks
              .map((t) => File(t.localPath!).uri.pathSegments.last)
              .toList()
            ..sort();
      expect(names, ['Artist - Same Name (2).mp3', 'Artist - Same Name.mp3']);

      // Legacy sone-transfer-* files are staged under a readable name on desktop share.
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('dev.sone.sone/desktop_share');
      String? copiedPath;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'copyFileToClipboard') {
              copiedPath = call.arguments as String?;
              return true;
            }
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final legacyFile = File('${root.path}/sone-transfer-abc123-0.mp3')
        ..writeAsStringSync('legacy');
      final ok = await copyFileToDesktopClipboard(
        legacyFile.path,
        title: 'Legacy Song',
        artist: 'Artist',
      );
      expect(ok, isTrue);
      expect(copiedPath, endsWith('Artist - Legacy Song.mp3'));
      expect(File(copiedPath!).existsSync(), isTrue);
    },
  );
}
