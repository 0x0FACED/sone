import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/local/remote_lyrics.dart';
import 'package:sone/src/lyrics.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  test('prefers adjacent .lrc sidecar over cache and network', () async {
    final dir = Directory.systemTemp.createTempSync('sone_lyrics_sidecar_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final db = sqlite3.open('${dir.path}/local.sqlite');
    addTearDown(db.dispose);

    final audioPath = '${dir.path}/01 - Harbor Lights.mp3';
    File(audioPath).writeAsBytesSync(const [1, 2, 3]);
    File('${dir.path}/01 - Harbor Lights.lrc').writeAsStringSync(
      '[00:03.50]Local sidecar line\n[00:08.00]Second sidecar line\n',
    );

    var networkCalls = 0;
    final store = RemoteLyricsStore(
      db: db,
      httpGet: (_) async {
        networkCalls++;
        return null;
      },
    );
    addTearDown(store.dispose);

    final result = await store.resolve(
      title: 'Harbor Lights',
      artist: 'Neon Coast',
      album: '',
      duration: const Duration(minutes: 3),
      localPath: audioPath,
      allowNetwork: true,
    );

    expect(result.status, LyricsOutcomeStatus.found);
    expect(result.lyrics?.source, LyricsSource.sidecar);
    expect(result.lyrics?.syncedLines.first.text, 'Local sidecar line');
    expect(networkCalls, 0);
  });

  test(
    'queries LRCLIB /api/get, caches in SQLite, and avoids repeat HTTP',
    () async {
      final dir = Directory.systemTemp.createTempSync('sone_lyrics_get_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final db = sqlite3.open('${dir.path}/local.sqlite');
      addTearDown(db.dispose);

      final requested = <Uri>[];
      final store = RemoteLyricsStore(
        db: db,
        httpGet: (uri) async {
          requested.add(uri);
          if (uri.host == 'lrclib.net' && uri.path == '/api/get') {
            return (
              statusCode: 200,
              body: Uint8List.fromList(
                utf8.encode(
                  jsonEncode({
                    'id': 42,
                    'trackName': 'Night Drive',
                    'artistName': 'Sone Band',
                    'albumName': 'Midnight',
                    'duration': 210.0,
                    'instrumental': false,
                    'plainLyrics': 'Driving through the rain',
                    'syncedLyrics': '[00:05.00]Driving through the rain',
                  }),
                ),
              ),
            );
          }
          return (statusCode: 404, body: Uint8List(0));
        },
      );
      addTearDown(store.dispose);

      final first = await store.resolve(
        title: '01 - Night Drive (Official Audio).mp3',
        artist: 'Sone Band feat. Guest',
        album: 'Midnight',
        duration: const Duration(seconds: 210),
        allowNetwork: true,
      );

      expect(first.status, LyricsOutcomeStatus.found);
      expect(first.lyrics?.isSynced, isTrue);
      expect(first.lyrics?.syncedLines.single.text, 'Driving through the rain');
      expect(requested, hasLength(1));
      expect(requested.single.path, '/api/get');
      expect(requested.single.queryParameters['track_name'], 'Night Drive');
      expect(requested.single.queryParameters['artist_name'], 'Sone Band');
      expect(requested.single.queryParameters['duration'], '210');

      // Second lookup comes cleanly from SQLite cache even with allowNetwork=false.
      final second = await store.resolve(
        title: 'Night Drive',
        artist: 'Sone Band',
        album: 'Midnight',
        duration: const Duration(seconds: 210),
        allowNetwork: false,
      );
      expect(second.status, LyricsOutcomeStatus.found);
      expect(
        second.lyrics?.syncedLines.single.text,
        'Driving through the rain',
      );
      expect(requested, hasLength(1));
    },
  );

  test(
    'falls back to /api/search and picks synced candidate closest to duration',
    () async {
      final dir = Directory.systemTemp.createTempSync('sone_lyrics_search_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final db = sqlite3.open('${dir.path}/local.sqlite');
      addTearDown(db.dispose);

      final requested = <Uri>[];
      final store = RemoteLyricsStore(
        db: db,
        httpGet: (uri) async {
          requested.add(uri);
          if (uri.path == '/api/get') {
            return (statusCode: 404, body: Uint8List(0));
          }
          if (uri.path == '/api/search') {
            return (
              statusCode: 200,
              body: Uint8List.fromList(
                utf8.encode(
                  jsonEncode([
                    {
                      'trackName': 'Blue Hours',
                      'artistName': 'The Northbound',
                      'duration': 187.0,
                      'plainLyrics': 'Unsynced plain text only',
                      'syncedLyrics': null,
                    },
                    {
                      'trackName': 'Blue Hours',
                      'artistName': 'The Northbound',
                      'duration': 188.0,
                      'plainLyrics': 'Synced best match',
                      'syncedLyrics': '[00:10.00]Synced best match',
                    },
                    {
                      'trackName': 'Blue Hours',
                      'artistName': 'The Northbound',
                      'duration': 400.0,
                      'plainLyrics': 'Wrong live version',
                      'syncedLyrics': '[00:10.00]Wrong live version',
                    },
                  ]),
                ),
              ),
            );
          }
          return (statusCode: 404, body: Uint8List(0));
        },
      );
      addTearDown(store.dispose);

      final res = await store.resolve(
        title: 'Blue Hours',
        artist: 'The Northbound',
        album: '',
        duration: const Duration(seconds: 187),
        allowNetwork: true,
      );

      expect(res.status, LyricsOutcomeStatus.found);
      expect(res.lyrics?.syncedLines.single.text, 'Synced best match');
      expect(requested.map((u) => u.path), ['/api/get', '/api/search']);
    },
  );

  test(
    'transient error is not cached negatively while 404 is cached until forceRefresh',
    () async {
      final dir = Directory.systemTemp.createTempSync('sone_lyrics_ttl_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final db = sqlite3.open('${dir.path}/local.sqlite');
      addTearDown(db.dispose);

      var mode = 'offline';
      var calls = 0;
      final store = RemoteLyricsStore(
        db: db,
        httpGet: (uri) async {
          calls++;
          if (mode == 'offline') return null;
          if (mode == 'missing') return (statusCode: 404, body: Uint8List(0));
          return (
            statusCode: 200,
            body: Uint8List.fromList(
              utf8.encode(
                jsonEncode({
                  'trackName': 'Signals',
                  'artistName': 'Orbit',
                  'syncedLyrics': '[00:02.00]Recovered line',
                }),
              ),
            ),
          );
        },
      );
      addTearDown(store.dispose);

      final err = await store.resolve(
        title: 'Signals',
        artist: 'Orbit',
        album: '',
        duration: Duration.zero,
        allowNetwork: true,
      );
      expect(err.status, LyricsOutcomeStatus.transientError);

      // Retry while now returning 404 -> cached negatively.
      mode = 'missing';
      final missing = await store.resolve(
        title: 'Signals',
        artist: 'Orbit',
        album: '',
        duration: Duration.zero,
        allowNetwork: true,
      );
      expect(missing.status, LyricsOutcomeStatus.notFound);
      final callsAfterMissing = calls;

      // Repeated lookup uses negative cache without calling HTTP.
      mode = 'found';
      final cachedMissing = await store.resolve(
        title: 'Signals',
        artist: 'Orbit',
        album: '',
        duration: Duration.zero,
        allowNetwork: true,
      );
      expect(cachedMissing.status, LyricsOutcomeStatus.notFound);
      expect(calls, callsAfterMissing);

      // forceRefresh bypasses negative cache and fetches lyrics.
      final refreshed = await store.resolve(
        title: 'Signals',
        artist: 'Orbit',
        album: '',
        duration: Duration.zero,
        allowNetwork: true,
        forceRefresh: true,
      );
      expect(refreshed.status, LyricsOutcomeStatus.found);
      expect(refreshed.lyrics?.syncedLines.single.text, 'Recovered line');
    },
  );
}
