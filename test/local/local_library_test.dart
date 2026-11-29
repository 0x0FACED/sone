import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/local/audio_metadata.dart';
import 'package:sone/src/local/local_library.dart';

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
}
