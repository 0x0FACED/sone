import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/local/audio_metadata.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  late Directory tempDir;
  late Directory musicDir;
  late Directory extraDir;
  late String dbPath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('sone_local_lib_');
    musicDir = Directory('${tempDir.path}/Music')..createSync();
    extraDir = Directory('${tempDir.path}/Downloads')..createSync();
    dbPath = '${tempDir.path}/local.sqlite';
    addTearDown(() => tempDir.delete(recursive: true));
  });

  test('migrates legacy macOS sandbox data once without overwriting', () {
    final home = Directory('${tempDir.path}/mac_home')..createSync();
    final legacy = Directory(
      '${home.path}/Library/Containers/dev.sone.sone/Data/Library/Application Support/sone',
    )..createSync(recursive: true);
    File('${legacy.path}/local.sqlite').writeAsStringSync('db');
    File('${legacy.path}/local.sqlite-wal').writeAsStringSync('wal');
    File('${legacy.path}/transferred_music/track.mp3')
      ..createSync(recursive: true)
      ..writeAsBytesSync([1, 2, 3]);

    migrateLegacyMacSandboxDataIfNeeded(home.path);
    final target = Directory('${home.path}/Library/Application Support/sone');
    expect(File('${target.path}/local.sqlite').readAsStringSync(), 'db');
    expect(File('${target.path}/local.sqlite-wal').readAsStringSync(), 'wal');
    expect(
      File('${target.path}/transferred_music/track.mp3').readAsBytesSync(),
      [1, 2, 3],
    );

    File('${legacy.path}/local.sqlite').writeAsStringSync('old');
    migrateLegacyMacSandboxDataIfNeeded(home.path);
    expect(File('${target.path}/local.sqlite').readAsStringSync(), 'db');
  });

  test(
    'scans default folders incrementally and persists across reopen',
    () async {
      final nested = Directory('${musicDir.path}/Artist')..createSync();
      final trackA = File('${musicDir.path}/first.mp3')..writeAsStringSync('a');
      final trackB = File('${nested.path}/second.flac')..writeAsStringSync('b');
      File('${musicDir.path}/.hidden.mp3').writeAsStringSync('ignore');
      File('${musicDir.path}/notes.txt').writeAsStringSync('ignore');

      var parsedCalls = 0;
      Future<AudioMetadata> parse(String path) async {
        parsedCalls++;
        return AudioMetadata(
          title: path.endsWith('first.mp3') ? 'First' : 'Second',
          artist: 'Local Artist',
          album: 'Local Album',
          duration: const Duration(seconds: 42),
        );
      }

      final library = await LocalLibraryController.open(
        databasePath: dbPath,
        defaultFolders: [
          LocalFolder(path: musicDir.path, label: 'Music', addedAtMs: 0),
        ],
        readMetadata: parse,
      );
      await library.rescan();

      expect(parsedCalls, 2);
      expect(library.folders.map((f) => f.label), ['Music']);
      expect(library.tracks.map((t) => t.title), ['First', 'Second']);
      expect(library.tracks.every((t) => t.isLocal), isTrue);
      expect(library.tracks.first.album, 'Local Album');
      await library.close();

      // Reopening loads cached tracks immediately without rescanning.
      var secondRunParses = 0;
      final reopened = await LocalLibraryController.open(
        databasePath: dbPath,
        defaultFolders: const [],
        readMetadata: (path) async {
          secondRunParses++;
          return parse(path);
        },
      );
      expect(reopened.tracks.map((t) => t.title), ['First', 'Second']);

      // Rescanning unchanged files skips metadata parsing.
      await reopened.rescan();
      expect(secondRunParses, 0);

      // Deleting a file and adding another updates SQLite on rescan.
      trackB.deleteSync();
      File('${musicDir.path}/third.ogg').writeAsStringSync('c');
      await reopened.rescan();
      expect(secondRunParses, 1);
      expect(reopened.tracks.length, 2);
      expect(
        reopened.tracks.map((t) => t.localPath),
        unorderedEquals([trackA.path, '${musicDir.path}/third.ogg']),
      );
      await reopened.close();
    },
  );

  test(
    'supports adding and removing folders without re-seeding defaults',
    () async {
      final library = await LocalLibraryController.open(
        databasePath: dbPath,
        defaultFolders: [
          LocalFolder(path: musicDir.path, label: 'Music', addedAtMs: 0),
        ],
        readMetadata: (path) async => const AudioMetadata(
          title: 'Demo',
          artist: 'Artist',
          album: '',
          duration: Duration(seconds: 10),
        ),
      );
      File('${extraDir.path}/downloaded.mp3').writeAsStringSync('x');

      expect(
        await library.addFolder('${tempDir.path}/does-not-exist'),
        isFalse,
      );
      expect(await library.addFolder(extraDir.path), isTrue);
      await library.rescan();
      expect(
        library.folders.map((f) => f.label),
        unorderedEquals(['Music', 'Downloads']),
      );
      expect(library.tracks.single.title, 'Demo');

      await library.removeFolder(musicDir.path);
      await library.removeFolder(extraDir.path);
      expect(library.folders, isEmpty);
      expect(library.tracks, isEmpty);
      await library.close();

      final reopened = await LocalLibraryController.open(
        databasePath: dbPath,
        defaultFolders: [
          LocalFolder(path: musicDir.path, label: 'Music', addedAtMs: 0),
        ],
      );
      expect(reopened.folders, isEmpty);
      await reopened.close();
    },
  );

  test(
    'removes catalog tracks without deleting files or user data and restores on explicit rescan',
    () async {
      final file = File('${musicDir.path}/song.mp3')
        ..writeAsStringSync('audio');
      final png = Uint8List.fromList([
        0x89,
        0x50,
        0x4E,
        0x47,
        0x0D,
        0x0A,
        0x1A,
        0x0A,
        ...List<int>.filled(300, 0x11),
      ]);
      var reads = 0;
      Future<AudioMetadata> parse(String _) async {
        reads++;
        return const AudioMetadata(
          title: 'Song',
          artist: 'Artist',
          album: 'Album',
          duration: Duration(seconds: 45),
        );
      }

      final library = await LocalLibraryController.open(
        databasePath: dbPath,
        defaultFolders: [
          LocalFolder(path: musicDir.path, label: 'Music', addedAtMs: 0),
        ],
        readMetadata: parse,
      );
      await library.rescan();
      final original = library.tracks.single;
      final playlist = library.createPlaylist(
        'Favorites',
        initialTrackKey: file.path,
      )!;
      await library.updateTrackMetadata(
        path: file.path,
        title: 'My Song',
        artist: 'My Artist',
        artworkBytes: png,
      );
      library.markEmbeddedResult(file.path, hasEmbedded: false);

      library.removeTracks({file.path, '${musicDir.path}/not-indexed.mp3'});
      expect(library.tracks, isEmpty);
      expect(library.folders, hasLength(1));
      expect(file.readAsStringSync(), 'audio');
      expect(library.userPlaylists.single.trackKeys, [file.path]);
      expect(library.hasCustomArtwork(file.path), isTrue);
      expect(await library.readCustomArtwork(file.path), png);
      expect(library.isKnownNoEmbedded(file.path), isTrue);
      await library.rescan(restoreRemoved: false);
      expect(library.tracks, isEmpty);
      expect(reads, 1);
      await library.close();

      final reopened = await LocalLibraryController.open(
        databasePath: dbPath,
        defaultFolders: const [],
        readMetadata: parse,
      );
      expect(reopened.tracks, isEmpty);
      await reopened.rescan(restoreRemoved: false);
      expect(reopened.tracks, isEmpty);
      expect(reads, 1);
      expect(reopened.userPlaylists.single.id, playlist.id);
      expect(reopened.userPlaylists.single.trackKeys, [file.path]);
      expect(await reopened.readCustomArtwork(file.path), png);

      await reopened.rescan();
      expect(reads, 2);
      expect(reopened.tracks.single.localPath, file.path);
      expect(reopened.tracks.single.chatId, original.chatId);
      expect(reopened.tracks.single.messageId, original.messageId);
      expect(reopened.tracks.single.title, 'My Song');
      expect(reopened.tracks.single.artist, 'My Artist');
      expect(await reopened.readCustomArtwork(file.path), png);
      expect(reopened.userPlaylists.single.trackKeys, [file.path]);
      await reopened.close();
    },
  );

  test('deletes only selected indexed files and leaves no exclusion', () async {
    final selected = File('${musicDir.path}/selected.ogg')
      ..writeAsStringSync('selected');
    final changed = File('${musicDir.path}/changed.ogg')
      ..writeAsStringSync('old');
    final outside = File('${extraDir.path}/outside.ogg')
      ..writeAsStringSync('outside');
    final library = LocalLibraryController.openSync(
      databasePath: dbPath,
      defaultFolders: [
        LocalFolder(path: musicDir.path, label: 'Music', addedAtMs: 0),
      ],
    );
    addTearDown(library.close);
    await library.rescan();
    changed.writeAsStringSync('replaced after the scan');

    expect(
      await library.deleteLocalFiles({
        selected.path,
        changed.path,
        outside.path,
      }),
      (deleted: 1, failed: 2),
    );
    expect(selected.existsSync(), isFalse);
    expect(changed.readAsStringSync(), 'replaced after the scan');
    expect(outside.readAsStringSync(), 'outside');
    expect(library.tracks.single.localPath, changed.path);

    await library.rescan();
    expect(library.tracks.single.localPath, changed.path);
    selected.writeAsStringSync('a new file at the same path');
    await library.rescan(restoreRemoved: false);
    expect(
      library.tracks.map((track) => track.localPath),
      unorderedEquals([changed.path, selected.path]),
    );
  });

  test('re-reads missing durations saved by the previous app', () async {
    final voice = File('${musicDir.path}/voice.ogg')
      ..writeAsStringSync('audio');
    final library = LocalLibraryController.openSync(
      databasePath: dbPath,
      defaultFolders: [
        LocalFolder(path: musicDir.path, label: 'Music', addedAtMs: 0),
      ],
    );
    await library.rescan();
    await library.close();
    final db = sqlite3.open(dbPath);
    db.execute('UPDATE local_track SET duration_revision = 1 WHERE path = ?', [
      voice.path,
    ]);
    db.dispose();

    final reopened = LocalLibraryController.openSync(
      databasePath: dbPath,
      readMetadata: (_) async => const AudioMetadata(
        title: 'voice',
        artist: '',
        album: '',
        duration: Duration(seconds: 97),
      ),
    );
    addTearDown(reopened.close);
    expect(reopened.tracks.single.duration, Duration.zero);
    await reopened.rescan(restoreRemoved: false);
    expect(reopened.tracks.single.duration, const Duration(seconds: 97));
  });

  test('removal wins over an in-flight metadata scan', () async {
    final file = File('${musicDir.path}/song.mp3')..writeAsStringSync('a');
    final reading = Completer<void>();
    final release = Completer<void>();
    var reads = 0;
    final library = await LocalLibraryController.open(
      databasePath: dbPath,
      defaultFolders: [
        LocalFolder(path: musicDir.path, label: 'Music', addedAtMs: 0),
      ],
      readMetadata: (_) async {
        reads++;
        if (reads == 2) {
          reading.complete();
          await release.future;
        }
        return const AudioMetadata(
          title: 'Song',
          artist: 'Artist',
          album: '',
          duration: Duration(seconds: 45),
        );
      },
    );
    await library.rescan();
    file.writeAsStringSync('changed');
    final scan = library.rescan();
    await reading.future;
    library.removeTracks({file.path});
    release.complete();
    await scan;

    expect(library.tracks, isEmpty);
    expect(reads, 2);
    expect(file.readAsStringSync(), 'changed');
    await library.rescan(restoreRemoved: false);
    expect(library.tracks, isEmpty);
    await library.rescan();
    expect(library.tracks.single.localPath, file.path);
    expect(reads, 3);
    await library.close();
  });

  test(
    'explicit rescan restores entries during an active background scan',
    () async {
      final removed = File('${musicDir.path}/removed.mp3')
        ..writeAsStringSync('a');
      final other = File('${musicDir.path}/other.mp3')..writeAsStringSync('b');
      final reading = Completer<void>();
      final release = Completer<void>();
      var block = false;
      final library = await LocalLibraryController.open(
        databasePath: dbPath,
        defaultFolders: [
          LocalFolder(path: musicDir.path, label: 'Music', addedAtMs: 0),
        ],
        readMetadata: (path) async {
          if (block && path == other.path) {
            block = false;
            reading.complete();
            await release.future;
          }
          return AudioMetadata(
            title: path,
            artist: '',
            album: '',
            duration: const Duration(seconds: 45),
          );
        },
      );
      await library.rescan();
      library.removeTracks({removed.path});
      other.writeAsStringSync('changed');
      block = true;
      final background = library.rescan(restoreRemoved: false);
      await reading.future;
      final explicit = library.rescan();
      final coalesced = library.rescan();
      expect(identical(explicit, coalesced), isTrue);
      release.complete();
      await Future.wait([background, explicit, coalesced]);
      expect(
        library.tracks.map((track) => track.localPath),
        unorderedEquals([removed.path, other.path]),
      );
      await library.close();
    },
  );

  test(
    'refreshes unchanged legacy durations once without replacing user data',
    () async {
      final file = File('${musicDir.path}/legacy.mp3')
        ..writeAsStringSync('audio');
      final unavailableFolder = '${tempDir.path}/unavailable';
      final unavailablePath = '$unavailableFolder/offline.mp3';
      final db = sqlite3.open(dbPath);
      db.execute('''
      CREATE TABLE local_folder (
        path TEXT PRIMARY KEY, label TEXT NOT NULL, added_at INTEGER NOT NULL
      );
      CREATE TABLE local_track (
        path TEXT PRIMARY KEY,
        folder_path TEXT NOT NULL REFERENCES local_folder(path) ON DELETE CASCADE,
        mtime_ms INTEGER NOT NULL, size INTEGER NOT NULL,
        title TEXT NOT NULL, artist TEXT NOT NULL, album TEXT NOT NULL,
        duration_us INTEGER NOT NULL
      );
    ''');
      db.execute('INSERT INTO local_folder VALUES (?, ?, 0)', [
        musicDir.path,
        'Music',
      ]);
      db.execute('INSERT INTO local_folder VALUES (?, ?, 1)', [
        unavailableFolder,
        'Offline',
      ]);
      final stat = file.statSync();
      db.execute('INSERT INTO local_track VALUES (?, ?, ?, ?, ?, ?, ?, ?)', [
        file.path,
        musicDir.path,
        stat.modified.millisecondsSinceEpoch,
        stat.size,
        'Original Title',
        'Original Artist',
        'Original Album',
        const Duration(seconds: 7673).inMicroseconds,
      ]);
      db.execute('INSERT INTO local_track VALUES (?, ?, 0, 1, ?, ?, ?, ?)', [
        unavailablePath,
        unavailableFolder,
        'Offline',
        '',
        '',
        const Duration(seconds: 100).inMicroseconds,
      ]);
      db.dispose();

      var reads = 0;
      Future<AudioMetadata> parse(String path) async {
        reads++;
        expect(path, file.path);
        return const AudioMetadata(
          title: 'Reader Title',
          artist: 'Reader Artist',
          album: 'Reader Album',
          duration: Duration(milliseconds: 380400),
        );
      }

      final library = await LocalLibraryController.open(
        databasePath: dbPath,
        defaultFolders: const [],
        readMetadata: parse,
      );
      final original = library.tracks.firstWhere(
        (track) => track.localPath == file.path,
      );
      final png = Uint8List.fromList([
        0x89,
        0x50,
        0x4E,
        0x47,
        0x0D,
        0x0A,
        0x1A,
        0x0A,
        ...List<int>.filled(300, 0x11),
      ]);
      await library.updateTrackMetadata(
        path: file.path,
        title: 'My Title',
        artist: 'My Artist',
        artworkBytes: png,
      );
      library.markEmbeddedResult(file.path, hasEmbedded: false);
      library.createPlaylist('Saved', initialTrackKey: file.path);
      await library.rescan(restoreRemoved: false);
      final refreshed = library.tracks.firstWhere(
        (track) => track.localPath == file.path,
      );
      expect(reads, 1);
      expect(refreshed.duration, const Duration(milliseconds: 380400));
      expect(refreshed.title, 'My Title');
      expect(refreshed.artist, 'My Artist');
      expect(refreshed.album, 'Reader Album');
      expect(refreshed.chatId, original.chatId);
      expect(refreshed.messageId, original.messageId);
      expect(
        library.tracks.map((track) => track.localPath),
        contains(unavailablePath),
      );
      expect(library.isKnownNoEmbedded(file.path), isTrue);
      expect(await library.readCustomArtwork(file.path), png);
      expect(library.userPlaylists.single.trackKeys, [file.path]);
      await library.rescan();
      expect(reads, 1);
      await library.close();

      final reopened = await LocalLibraryController.open(
        databasePath: dbPath,
        defaultFolders: const [],
        readMetadata: parse,
      );
      await reopened.rescan(restoreRemoved: false);
      expect(reads, 1);
      expect(
        reopened.tracks
            .firstWhere((track) => track.localPath == file.path)
            .duration,
        const Duration(milliseconds: 380400),
      );
      expect(await reopened.readCustomArtwork(file.path), png);
      expect(reopened.userPlaylists.single.trackKeys, [file.path]);
      await reopened.close();
    },
  );

  test(
    'failed legacy duration refresh preserves the catalog and retries safely',
    () async {
      final file = File('${musicDir.path}/song.mp3')
        ..writeAsStringSync('audio');
      final library = await LocalLibraryController.open(
        databasePath: dbPath,
        defaultFolders: [
          LocalFolder(path: musicDir.path, label: 'Music', addedAtMs: 0),
        ],
        readMetadata: (_) async => const AudioMetadata(
          title: 'Song',
          artist: 'Artist',
          album: 'Album',
          duration: Duration(seconds: 7673),
        ),
      );
      await library.rescan();
      await library.close();
      final db = sqlite3.open(dbPath);
      db.execute('UPDATE local_track SET duration_revision = 0');
      db.dispose();

      var reads = 0;
      final reopened = await LocalLibraryController.open(
        databasePath: dbPath,
        defaultFolders: const [],
        readMetadata: (_) async {
          reads++;
          if (reads == 1) {
            throw const FileSystemException('Temporarily unreadable');
          }
          return AudioMetadata(
            title: 'Song',
            artist: 'Artist',
            album: 'Album',
            duration: reads == 2
                ? Duration.zero
                : const Duration(milliseconds: 380400),
          );
        },
      );
      await reopened.rescan(restoreRemoved: false);
      expect(reopened.error, isNotNull);
      expect(reopened.tracks.single.localPath, file.path);
      expect(reopened.tracks.single.duration, const Duration(seconds: 7673));
      await reopened.rescan(restoreRemoved: false);
      expect(reopened.error, isNull);
      expect(reopened.tracks.single.duration, const Duration(seconds: 7673));
      await reopened.rescan(restoreRemoved: false);
      expect(
        reopened.tracks.single.duration,
        const Duration(milliseconds: 380400),
      );
      await reopened.rescan(restoreRemoved: false);
      expect(reads, 3);
      expect(file.readAsStringSync(), 'audio');
      await reopened.close();
    },
  );

  test(
    'persists track metadata and custom cover overrides across rescans and restarts',
    () async {
      final png = Uint8List.fromList([
        0x89,
        0x50,
        0x4E,
        0x47,
        0x0D,
        0x0A,
        0x1A,
        0x0A,
        ...List<int>.filled(300, 0x11),
      ]);
      final file = File('${musicDir.path}/raw.mp3')..writeAsStringSync('abc');
      final library = await LocalLibraryController.open(
        databasePath: dbPath,
        defaultFolders: [
          LocalFolder(path: musicDir.path, label: 'Music', addedAtMs: 0),
        ],
        readMetadata: (_) async => const AudioMetadata(
          title: 'Original Title',
          artist: 'Original Artist',
          album: 'Album',
          duration: Duration(seconds: 120),
        ),
      );
      await library.rescan();
      expect(library.tracks.single.title, 'Original Title');

      final path = library.tracks.single.localPath!;
      await library.updateTrackMetadata(
        path: path,
        title: 'Custom Title',
        artist: 'Custom Artist',
        artworkBytes: png,
      );
      expect(library.tracks.single.title, 'Custom Title');
      expect(library.tracks.single.artist, 'Custom Artist');
      expect(library.hasCustomArtwork(path), isTrue);
      expect(await library.readCustomArtwork(path), png);

      // Re-scanning after file modification preserves custom user edits.
      file.writeAsStringSync('abcdef');
      file.setLastModifiedSync(DateTime.now().add(const Duration(seconds: 5)));
      await library.rescan();
      expect(library.tracks.single.title, 'Custom Title');
      expect(library.tracks.single.artist, 'Custom Artist');
      await library.close();

      final reopened = await LocalLibraryController.open(
        databasePath: dbPath,
        defaultFolders: const [],
      );
      expect(reopened.tracks.single.title, 'Custom Title');
      expect(reopened.tracks.single.artist, 'Custom Artist');
      expect(reopened.hasCustomArtwork(path), isTrue);
      expect(await reopened.readCustomArtwork(path), png);

      await reopened.updateTrackMetadata(
        path: path,
        title: 'Custom Title',
        artist: 'Custom Artist',
        clearArtwork: true,
      );
      expect(reopened.hasCustomArtwork(path), isFalse);
      expect(await reopened.readCustomArtwork(path), isNull);
      await reopened.close();
    },
  );

  test('persists user playlists across reopen', () async {
    File('${musicDir.path}/one.mp3').writeAsStringSync('1');
    File('${musicDir.path}/two.mp3').writeAsStringSync('2');
    final library = await LocalLibraryController.open(
      databasePath: dbPath,
      defaultFolders: [
        LocalFolder(path: musicDir.path, label: 'Music', addedAtMs: 0),
      ],
      readMetadata: (path) async => AudioMetadata(
        title: path.endsWith('one.mp3') ? 'Track One' : 'Track Two',
        artist: 'Artist',
        album: '',
        duration: const Duration(seconds: 80),
      ),
    );
    await library.rescan();
    final tracks = library.tracks;
    final created = library.createPlaylist(
      'Night Drive',
      initialTrackKey: tracks.first.localPath,
    );
    expect(created, isNotNull);
    library.addTracksToPlaylist(created!.id, [tracks.last.localPath!]);
    library.renamePlaylist(created.id, 'Late Night');
    expect(library.userPlaylists.single.name, 'Late Night');
    expect(library.userPlaylists.single.trackKeys.length, 2);
    await library.close();

    final reopened = await LocalLibraryController.open(
      databasePath: dbPath,
      defaultFolders: const [],
    );
    expect(reopened.userPlaylists.single.name, 'Late Night');
    expect(reopened.userPlaylists.single.trackKeys, [
      tracks.first.localPath,
      tracks.last.localPath,
    ]);
    reopened.removeTrackFromPlaylist(created.id, tracks.first.localPath!);
    expect(reopened.userPlaylists.single.trackKeys, [tracks.last.localPath]);
    reopened.deletePlaylist(created.id);
    expect(reopened.userPlaylists, isEmpty);
    await reopened.close();
  });

  test(
    'hides exact duplicates automatically, preserves remixes/mashups, and flags similar pairs',
    () async {
      final identicalPayload = List<int>.generate(2048, (i) => i % 251);
      final exactA = File('${musicDir.path}/Night.mp3')
        ..writeAsBytesSync(identicalPayload);
      final exactB = File('${musicDir.path}/Night (1).mp3')
        ..writeAsBytesSync(identicalPayload);
      final remix = File('${musicDir.path}/Night (Club Remix).mp3')
        ..writeAsBytesSync(List<int>.generate(2048, (i) => (i * 3) % 251));
      final mashup = File('${musicDir.path}/Night (Sone Mashup).mp3')
        ..writeAsBytesSync(List<int>.generate(2048, (i) => (i * 5) % 251));
      final diffBitrateA = File('${musicDir.path}/Dawn_hq.mp3')
        ..writeAsBytesSync(List<int>.generate(3000, (i) => (i * 7) % 251));
      final diffBitrateB = File('${extraDir.path}/Dawn.mp3')
        ..writeAsBytesSync(List<int>.generate(1500, (i) => (i * 11) % 251));

      final library = await LocalLibraryController.open(
        databasePath: dbPath,
        defaultFolders: [
          LocalFolder(path: musicDir.path, label: 'Music', addedAtMs: 0),
          LocalFolder(path: extraDir.path, label: 'Downloads', addedAtMs: 0),
        ],
        readMetadata: (path) async {
          if (path.contains('Club Remix')) {
            return const AudioMetadata(
              title: 'Night (Club Remix)',
              artist: 'Artist',
              album: '',
              duration: Duration(seconds: 210),
            );
          }
          if (path.contains('Mashup')) {
            return const AudioMetadata(
              title: 'Night (Sone Mashup)',
              artist: 'Artist',
              album: '',
              duration: Duration(seconds: 210),
            );
          }
          if (path.contains('Dawn')) {
            return AudioMetadata(
              title: 'Dawn',
              artist: 'Artist',
              album: '',
              duration: Duration(seconds: path.contains('hq') ? 180 : 181),
            );
          }
          return const AudioMetadata(
            title: 'Night',
            artist: 'Artist',
            album: '',
            duration: Duration(seconds: 210),
          );
        },
      );
      await library.rescan();

      final paths = library.tracks.map((t) => t.localPath).toList();
      expect(paths, contains(exactA.path));
      expect(paths, isNot(contains(exactB.path)));
      expect(paths, contains(remix.path));
      expect(paths, contains(mashup.path));

      expect(library.pendingDuplicateGroups.length, 1);
      final group = library.pendingDuplicateGroups.single;
      expect(
        group.candidates.map((c) => c.path),
        unorderedEquals([diffBitrateA.path, diffBitrateB.path]),
      );

      // Keep only the higher-quality file without deleting the hidden one from disk.
      library.keepOnlyDuplicateCandidate(group, diffBitrateA.path);
      expect(library.pendingDuplicateGroups, isEmpty);
      expect(
        library.tracks.map((t) => t.localPath),
        contains(diffBitrateA.path),
      );
      expect(
        library.tracks.map((t) => t.localPath),
        isNot(contains(diffBitrateB.path)),
      );
      expect(diffBitrateB.existsSync(), isTrue);
      await library.close();
    },
  );
  test(
    'startup metadata revision repairs tags once without restoring removals or edits',
    () async {
      File tagged(String name, String artist) {
        final comments = [
          'TITLE=$name',
          'AUTHOR=$artist',
          'ALBUM=Tagged album',
        ];
        List<int> u32(int value) => [
          value & 255,
          value >> 8 & 255,
          value >> 16 & 255,
          value >> 24 & 255,
        ];
        final block = <int>[...u32(0), ...u32(comments.length)];
        for (final comment in comments) {
          final bytes = utf8.encode(comment);
          block.addAll([...u32(bytes.length), ...bytes]);
        }
        return File('${musicDir.path}/$name.flac')..writeAsBytesSync([
          ...ascii.encode('fLaC'),
          0x84,
          block.length >> 16,
          block.length >> 8 & 255,
          block.length & 255,
          ...block,
        ]);
      }

      final plain = tagged('Plain', 'Автор');
      final edited = tagged('Edited', 'Another author');
      final removed = tagged('Removed', 'Removed author');
      final library = LocalLibraryController.openSync(
        databasePath: dbPath,
        defaultFolders: [
          LocalFolder(path: musicDir.path, label: 'Music', addedAtMs: 0),
        ],
      );
      await library.rescan(restoreRemoved: false);
      await library.updateTrackMetadata(
        path: edited.path,
        title: 'My title',
        artist: '',
      );
      library.removeTracks({removed.path});
      final playlist = library.createPlaylist(
        'Keep',
        initialTrackKey: removed.path,
      )!;
      await library.close();
      final db = sqlite3.open(dbPath);
      db.execute(
        "UPDATE local_track SET artist = '', album = '', metadata_revision = 0",
      );
      db.dispose();

      var reads = 0;
      final reopened = LocalLibraryController.openSync(
        databasePath: dbPath,
        defaultFolders: const [],
        readMetadata: (path) {
          reads++;
          return readAudioMetadata(path);
        },
      );
      await reopened.rescan(restoreRemoved: false);
      expect(reads, 2);
      expect(reopened.tracks, hasLength(2));
      final repaired = reopened.tracks.singleWhere(
        (track) => track.localPath == plain.path,
      );
      expect(repaired.artist, 'Автор');
      expect(repaired.album, 'Tagged album');
      final explicit = reopened.tracks.singleWhere(
        (track) => track.localPath == edited.path,
      );
      expect(explicit.title, 'My title');
      expect(explicit.artist, '');
      expect(reopened.userPlaylists.single.id, playlist.id);
      expect(reopened.userPlaylists.single.trackKeys, [removed.path]);
      expect(removed.existsSync(), isTrue);
      await reopened.rescan(restoreRemoved: false);
      expect(reads, 2);
      await reopened.close();
    },
  );
}
