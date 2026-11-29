import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/local/audio_metadata.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/local/remote_artwork.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  final validPng = Uint8List.fromList([
    0x89,
    0x50,
    0x4E,
    0x47,
    0x0D,
    0x0A,
    0x1A,
    0x0A,
    ...List<int>.filled(300, 0x2A),
  ]);

  test(
    'cascades through iTunes -> Deezer -> MusicBrainz/CoverArtArchive and caches on disk',
    () async {
      final dir = Directory.systemTemp.createTempSync('sone_remote_art_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final db = sqlite3.open('${dir.path}/local.sqlite');
      addTearDown(db.dispose);

      final requested = <Uri>[];
      var allowNetworkReply = true;
      Future<({int statusCode, Uint8List body})?> fakeGet(Uri uri) async {
        requested.add(uri);
        if (!allowNetworkReply) return null;
        if (uri.host == 'itunes.apple.com') {
          return (
            statusCode: 200,
            body: Uint8List.fromList(utf8.encode('{"results":[]}')),
          );
        }
        if (uri.host == 'api.deezer.com') {
          return (
            statusCode: 200,
            body: Uint8List.fromList(
              utf8.encode(
                jsonEncode({
                  'data': [
                    {
                      'title': 'Night Drive',
                      'artist': {'name': 'Sone Band'},
                      'album': {
                        'title': 'Midnight',
                        'cover_xl': 'https://cdn-images.dzcdn.net/cover.png',
                      },
                    },
                  ],
                }),
              ),
            ),
          );
        }
        if (uri.host == 'cdn-images.dzcdn.net') {
          return (statusCode: 200, body: validPng);
        }
        return (statusCode: 404, body: Uint8List(0));
      }

      final store = RemoteArtworkStore(
        db: db,
        cacheDir: Directory('${dir.path}/artwork_cache'),
        httpGet: fakeGet,
      );
      addTearDown(store.dispose);

      // First lookup falls through iTunes (empty) to Deezer and caches image on disk.
      final fetched = await store.resolve(
        title: '01 - Night Drive (Official Audio).mp3',
        artist: 'Sone Band feat. Guest',
        album: 'Midnight',
        allowNetwork: true,
      );
      expect(fetched, validPng);
      expect(requested.map((u) => u.host), [
        'itunes.apple.com',
        'api.deezer.com',
        'cdn-images.dzcdn.net',
      ]);
      expect(
        Directory(
          '${dir.path}/artwork_cache',
        ).listSync().whereType<File>().length,
        1,
      );

      // Second lookup (even for a different track on the same album and offline)
      // hits the disk cache with zero network requests.
      requested.clear();
      allowNetworkReply = false;
      final cached = await store.resolve(
        title: '02 - Dawn.mp3',
        artist: 'Sone Band',
        album: 'Midnight',
        allowNetwork: false,
      );
      expect(cached, validPng);
      expect(requested, isEmpty);
    },
  );

  test(
    'falls back to MusicBrainz + CoverArtArchive when iTunes and Deezer miss',
    () async {
      final dir = Directory.systemTemp.createTempSync('sone_remote_mb_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final db = sqlite3.open('${dir.path}/local.sqlite');
      addTearDown(db.dispose);

      Future<({int statusCode, Uint8List body})?> fakeGet(Uri uri) async {
        if (uri.host == 'itunes.apple.com') {
          return (
            statusCode: 200,
            body: Uint8List.fromList(utf8.encode('{"results":[]}')),
          );
        }
        if (uri.host == 'api.deezer.com') {
          return (
            statusCode: 200,
            body: Uint8List.fromList(utf8.encode('{"data":[]}')),
          );
        }
        if (uri.host == 'musicbrainz.org') {
          return (
            statusCode: 200,
            body: Uint8List.fromList(
              utf8.encode(
                jsonEncode({
                  'recordings': [
                    {
                      'releases': [
                        {'id': 'mbid-1234'},
                      ],
                    },
                  ],
                }),
              ),
            ),
          );
        }
        if (uri.host == 'coverartarchive.org' &&
            uri.path == '/release/mbid-1234/front-500') {
          return (statusCode: 200, body: validPng);
        }
        return (statusCode: 404, body: Uint8List(0));
      }

      final store = RemoteArtworkStore(
        db: db,
        cacheDir: Directory('${dir.path}/artwork_cache'),
        httpGet: fakeGet,
      );
      addTearDown(store.dispose);

      final bytes = await store.resolve(
        title: 'Obscure Single',
        artist: 'Indie Artist',
        album: '',
        allowNetwork: true,
      );
      expect(bytes, validPng);
    },
  );

  test(
    'persists toggle in LocalLibraryController and skips network when off',
    () async {
      final dir = Directory.systemTemp.createTempSync('sone_remote_pref_');
      addTearDown(() => dir.deleteSync(recursive: true));
      var hits = 0;

      const emptyMeta = AudioMetadata(
        title: '',
        artist: '',
        album: '',
        duration: Duration.zero,
      );

      final lib = LocalLibraryController.openSync(
        databasePath: '${dir.path}/local.sqlite',
        defaultFolders: const [],
        readMetadata: (_) async => emptyMeta,
        remoteArtworkNetwork: true,
        remoteHttpGet: (uri) async {
          hits++;
          return (
            statusCode: 200,
            body: Uint8List.fromList(utf8.encode('{"results":[]}')),
          );
        },
      );

      expect(lib.remoteArtworkEnabled, isTrue);
      await lib.setRemoteArtworkEnabled(false);
      expect(lib.remoteArtworkEnabled, isFalse);

      final disabledResult = await lib.resolveRemoteArtwork(
        title: 'Test Track',
        artist: 'Test Artist',
        album: '',
      );
      expect(disabledResult, isNull);
      expect(hits, 0);
      await lib.close();

      // Reopen and verify toggle persisted as false.
      final reopened = LocalLibraryController.openSync(
        databasePath: '${dir.path}/local.sqlite',
        defaultFolders: const [],
        readMetadata: (_) async => emptyMeta,
      );
      expect(reopened.remoteArtworkEnabled, isFalse);
      await reopened.close();
    },
  );

  test(
    'splits comma-separated Telegram track filenames into artist and title',
    () {
      expect(
        RemoteArtworkStore.buildCacheKey(
          title: 'Rammstein,Deutschland (1).mp3',
          artist: '',
          album: '',
        ),
        'track|rammstein|deutschland',
      );
    },
  );

  test(
    'persists no-embedded probe status across restarts and resets on file change',
    () async {
      final dir = Directory.systemTemp.createTempSync('sone_embedded_state_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final musicDir = Directory('${dir.path}/music')..createSync();
      final songFile = File('${musicDir.path}/song.mp3')
        ..writeAsBytesSync([0x01, 0x02, 0x03]);
      final canonicalSongPath = File(
        '${musicDir.resolveSymbolicLinksSync()}/song.mp3',
      ).path;

      const meta = AudioMetadata(
        title: 'Song',
        artist: 'Artist',
        album: '',
        duration: Duration(seconds: 10),
      );

      final lib = LocalLibraryController.openSync(
        databasePath: '${dir.path}/local.sqlite',
        defaultFolders: const [],
        readMetadata: (_) async => meta,
      );
      await lib.addFolder(musicDir.path);
      expect(lib.isKnownNoEmbedded(canonicalSongPath), isFalse);

      lib.markEmbeddedResult(canonicalSongPath, hasEmbedded: false);
      expect(lib.isKnownNoEmbedded(canonicalSongPath), isTrue);
      await lib.close();

      final reopened = LocalLibraryController.openSync(
        databasePath: '${dir.path}/local.sqlite',
        defaultFolders: const [],
        readMetadata: (_) async => meta,
      );
      expect(reopened.isKnownNoEmbedded(canonicalSongPath), isTrue);

      songFile.writeAsBytesSync([0x01, 0x02, 0x03, 0x04, 0x05]);
      songFile.setLastModifiedSync(
        DateTime.now().add(const Duration(seconds: 5)),
      );
      await reopened.rescan();
      expect(reopened.isKnownNoEmbedded(canonicalSongPath), isFalse);
      await reopened.close();
    },
  );

  test(
    'readCachedRemoteArtwork serves cached bytes offline without network hits',
    () async {
      final dir = Directory.systemTemp.createTempSync('sone_cached_only_');
      addTearDown(() => dir.deleteSync(recursive: true));
      const emptyMeta = AudioMetadata(
        title: '',
        artist: '',
        album: '',
        duration: Duration.zero,
      );

      var hits = 0;
      Future<({int statusCode, Uint8List body})?> fakeGet(Uri uri) async {
        hits++;
        if (uri.host == 'itunes.apple.com') {
          return (
            statusCode: 200,
            body: Uint8List.fromList(
              utf8.encode(
                jsonEncode({
                  'results': [
                    {
                      'artistName': 'Cached Artist',
                      'trackName': 'Cached Song',
                      'artworkUrl100':
                          'https://is1-ssl.mzstatic.com/art100.png',
                    },
                  ],
                }),
              ),
            ),
          );
        }
        if (uri.host == 'is1-ssl.mzstatic.com') {
          return (statusCode: 200, body: validPng);
        }
        return (statusCode: 404, body: Uint8List(0));
      }

      final lib = LocalLibraryController.openSync(
        databasePath: '${dir.path}/local.sqlite',
        defaultFolders: const [],
        readMetadata: (_) async => emptyMeta,
        remoteArtworkNetwork: true,
        remoteHttpGet: fakeGet,
      );
      final fetched = await lib.resolveRemoteArtwork(
        title: 'Cached Song',
        artist: 'Cached Artist',
        album: '',
      );
      expect(fetched, validPng);
      expect(hits, 2);
      await lib.close();

      hits = 0;
      final reopened = LocalLibraryController.openSync(
        databasePath: '${dir.path}/local.sqlite',
        defaultFolders: const [],
        readMetadata: (_) async => emptyMeta,
        remoteArtworkNetwork: true,
        remoteHttpGet: fakeGet,
      );
      await reopened.setRemoteArtworkEnabled(false);

      final cachedOnly = await reopened.readCachedRemoteArtwork(
        title: 'Cached Song',
        artist: 'Cached Artist',
        album: '',
      );
      expect(cachedOnly, validPng);
      expect(hits, 0);
      await reopened.close();
    },
  );
}
