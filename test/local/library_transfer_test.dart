import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/transfer/lan_transfer.dart';

void main() {
  late Directory root;
  setUp(() => root = Directory.systemTemp.createTempSync('sone_transfer_'));
  tearDown(() => root.deleteSync(recursive: true));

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

  test('LAN transfer merges edits and ordered references and survives reopen', () async {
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
    final cover = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAIAAADZF8uwAAABmklEQVQY0wXBy47SUBgA4P9cei8gKZcOGY3E0Yw6a5fO3qVb'
      'X8A3c+UbmGiMGyeROBoGhIIBpnJpej8tnF79PvQlHV8rmuso+s6XFDy9yMJfdrvXfWZeAuTsYLNWSd6+u5pA1J8wq3B0Xqxu'
      'fopR+ScNGy7jfPYtLImcUf9DEryxt/6oIi/H1voVk6JcTMzF104Na5Mfp1slwO3L5ug2nAvqnkaacY4Fzk+ERAZL1urB1nC'
      'gLypa3Me8WZ+lQzd1vxdW7tGVJlP5UWkJf6umIZKsjUhlPF+6pXSzKT7hze/yozTfm/Fny7IvMrufH8tTP7olL15f4ya2'
      'VjGgE35K4HEtOVupltieNUSn4cw8lNHkNF4STO3zXZSXND3CJPV0Ac06g16ww/Oh8KTw0PuHMCLGSCwUsd/dVH4o5FBImp'
      'SJMTeHQldTzH/0MDB9EZFAj+VAhSsftgCUJcoAMsO+r9oieD3SaZV3P3yuqkoQB8SGRBNhUQLS6+yAmLeMaRQgHT8wqnAF'
      'tQCgQYsBKoDLcIaAH6nWknCYTP8Dyqje6s5/+nMAAAAASUVORK5CYII=',
    );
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
    final list = sender.createPlaylist('Road', initialTrackKey: newAudio.path)!;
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
    expect(imported, startsWith('${root.path}/desktop/transferred_music/'));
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
  });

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

      final cover = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAIAAADZF8uwAAABmklEQVQY0wXBy47SUBgA4P9cei8gKZcOGY3E0Yw6a5fO3qVb'
        'X8A3c+UbmGiMGyeROBoGhIIBpnJpej8tnF79PvQlHV8rmuso+s6XFDy9yMJfdrvXfWZeAuTsYLNWSd6+u5pA1J8wq3B0Xqxu'
        'fopR+ScNGy7jfPYtLImcUf9DEryxt/6oIi/H1voVk6JcTMzF104Na5Mfp1slwO3L5ug2nAvqnkaacY4Fzk+ERAZL1urB1nC'
        'gLypa3Me8WZ+lQzd1vxdW7tGVJlP5UWkJf6umIZKsjUhlPF+6pXSzKT7hze/yozTfm/Fny7IvMrufH8tTP7olL15f4ya2'
        'VjGgE35K4HEtOVupltieNUSn4cw8lNHkNF4STO3zXZSXND3CJPV0Ac06g16ww/Oh8KTw0PuHMCLGSCwUsd/dVH4o5FBImp'
        'SJMTeHQldTzH/0MDB9EZFAj+VAhSsftgCUJcoAMsO+r9oieD3SaZV3P3yuqkoQB8SGRBNhUQLS6+yAmLeMaRQgHT8wqnAF'
        'tQCgQYsBKoDLcIaAH6nWknCYTP8Dyqje6s5/+nMAAAAASUVORK5CYII=',
      );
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
}
