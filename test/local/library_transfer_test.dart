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
}
