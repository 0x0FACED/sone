import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:sqlite3/sqlite3.dart';

import '../lyrics.dart';
import 'remote_lookup_support.dart';

const _maxSidecarBytes = 512 * 1024;
const _negativeTtlMs = 7 * 24 * 60 * 60 * 1000;

/// Returns the expected `.lrc` sidecar file path alongside [audioPath].
String sidecarLrcPathFor(String audioPath) {
  final lastSlash = math.max(
    audioPath.lastIndexOf('/'),
    audioPath.lastIndexOf('\\'),
  );
  final lastDot = audioPath.lastIndexOf('.');
  if (lastDot > lastSlash + 1) {
    return '${audioPath.substring(0, lastDot)}.lrc';
  }
  return '$audioPath.lrc';
}

/// Reads and validates an adjacent `.lrc` file synchronously, returning its raw
/// UTF-8 text or `null` when missing, oversized, or unparseable.
String? readRawSidecarLrcSync(String audioPath) {
  final file = File(sidecarLrcPathFor(audioPath));
  try {
    if (!file.existsSync()) return null;
    final len = file.lengthSync();
    if (len <= 0 || len > _maxSidecarBytes) return null;
    final raw = utf8.decode(file.readAsBytesSync(), allowMalformed: true);
    if (parseLrc(raw, source: LyricsSource.sidecar) == null) return null;
    return raw;
  } on FileSystemException {
    return null;
  }
}

/// Atomically writes [lrcContent] to the `.lrc` sidecar alongside [audioPath].
/// Returns `false` if the target directory is not writable.
bool writeSidecarLrcSync(String audioPath, String lrcContent) {
  final target = File(sidecarLrcPathFor(audioPath));
  final temp = File('${target.path}.tmp');
  try {
    temp.writeAsStringSync(lrcContent, flush: true);
    temp.renameSync(target.path);
    return true;
  } on FileSystemException {
    try {
      if (temp.existsSync()) temp.deleteSync();
    } on FileSystemException {
      // Ignore temp cleanup failure.
    }
    return false;
  }
}

/// Quietly removes the `.lrc` sidecar alongside [audioPath], if present.
bool deleteSidecarLrcSync(String audioPath) {
  final target = File(sidecarLrcPathFor(audioPath));
  try {
    if (target.existsSync()) target.deleteSync();
    return true;
  } on FileSystemException {
    return false;
  }
}

/// Reads and parses an adjacent `.lrc` file for a local audio track, if present.
Future<TrackLyrics?> readSidecarLyrics(String audioPath) async {
  final file = File(sidecarLrcPathFor(audioPath));
  if (!await file.exists()) return null;
  try {
    final len = await file.length();
    if (len <= 0 || len > _maxSidecarBytes) return null;
    final bytes = await file.readAsBytes();
    final raw = utf8.decode(bytes, allowMalformed: true);
    return parseLrc(raw, source: LyricsSource.sidecar);
  } on FileSystemException {
    return null;
  }
}

final class _LyricsJob {
  _LyricsJob({required this.key});

  final String key;
  final Completer<LyricsLookupResult> completer =
      Completer<LyricsLookupResult>();
  final List<bool Function()> cancelChecks = [];
  bool hasUncheckedWatcher = false;

  bool get allCancelled =>
      !hasUncheckedWatcher &&
      cancelChecks.isNotEmpty &&
      cancelChecks.every((check) => check());
}

/// Resolves synced/plain lyrics from local `.lrc` sidecars, SQLite cache,
/// and the LRCLIB public API.
final class RemoteLyricsStore {
  RemoteLyricsStore({
    required Database db,
    bool networkEnabled = true,
    RemoteHttpGet? httpGet,
    DateTime Function()? now,
  }) : _db = db,
       _networkEnabled = networkEnabled,
       _now = now ?? DateTime.now {
    _httpGet = httpGet ?? _http.get;
    ensureSchema();
  }

  final Database _db;
  final bool _networkEnabled;
  final DateTime Function() _now;
  late final RemoteHttpGet _httpGet;
  final _http = RemoteLookupHttp(
    userAgent: 'Sone/1.5.2 (https://github.com/0x0FACED/sone)',
    accept: 'application/json',
    maxBytes: 1024 * 1024,
  );
  bool _disposed = false;
  final _jobs = <String, _LyricsJob>{};

  void ensureSchema() {
    _db.execute('''
      CREATE TABLE IF NOT EXISTS remote_lyrics_cache (
        cache_key TEXT PRIMARY KEY,
        status TEXT NOT NULL,
        provider TEXT NOT NULL,
        synced_lrc TEXT NOT NULL,
        plain_lyrics TEXT NOT NULL,
        updated_at INTEGER NOT NULL
      );
    ''');
  }

  /// Resolves lyrics for the given track metadata/local path.
  Future<LyricsLookupResult> resolve({
    required String title,
    required String artist,
    required String album,
    required Duration duration,
    String? localPath,
    required bool allowNetwork,
    bool forceRefresh = false,
    bool Function()? isCancelled,
  }) async {
    if (_disposed) return const LyricsLookupResult.notFound();

    if (localPath != null && localPath.isNotEmpty) {
      final sidecar = await readSidecarLyrics(localPath);
      if (_disposed || (isCancelled?.call() ?? false)) {
        return const LyricsLookupResult.notFound();
      }
      if (sidecar != null) {
        return LyricsLookupResult.found(sidecar);
      }
    }

    final split = splitCommaMetadata(title: title, artist: artist);
    final cleanedTitle = cleanRemoteTerm(
      split.title,
      isPlaceholder: isPlaceholderTitle,
    );
    final cleanedArtist = cleanRemoteTerm(
      split.artist,
      isPlaceholder: isPlaceholderArtist,
    );
    final cleanedAlbum = cleanRemoteTerm(
      album,
      isPlaceholder: isPlaceholderAlbum,
    );

    final key = buildCacheKey(
      title: split.title,
      artist: split.artist,
      album: album,
    );
    if (key == null) return const LyricsLookupResult.notFound();

    if (!forceRefresh) {
      final cached = _readCached(key);
      if (cached != null) return cached;
    }

    if (!allowNetwork || !_networkEnabled || _disposed) {
      return const LyricsLookupResult.notFound();
    }
    if (isCancelled?.call() ?? false) {
      return const LyricsLookupResult.notFound();
    }

    final jobKey = forceRefresh ? '$key#refresh' : key;
    final existing = _jobs[jobKey];
    if (existing != null) {
      if (isCancelled == null) {
        existing.hasUncheckedWatcher = true;
      } else {
        existing.cancelChecks.add(isCancelled);
      }
      return existing.completer.future;
    }

    final job = _LyricsJob(key: jobKey);
    if (isCancelled == null) {
      job.hasUncheckedWatcher = true;
    } else {
      job.cancelChecks.add(isCancelled);
    }
    _jobs[jobKey] = job;
    unawaited(
      _runJob(
        job: job,
        cacheKey: key,
        title: cleanedTitle,
        artist: cleanedArtist,
        album: cleanedAlbum,
        duration: duration,
      ),
    );
    return job.completer.future;
  }

  Future<void> _runJob({
    required _LyricsJob job,
    required String cacheKey,
    required String title,
    required String artist,
    required String album,
    required Duration duration,
  }) async {
    try {
      final result = await _fetchFromLrclib(
        job: job,
        title: title,
        artist: artist,
        album: album,
        duration: duration,
      );
      if (!_disposed && !job.allCancelled) {
        _persistOutcome(cacheKey, result);
      }
      if (!job.completer.isCompleted) {
        job.completer.complete(result);
      }
    } catch (_) {
      if (!job.completer.isCompleted) {
        job.completer.complete(const LyricsLookupResult.transientError());
      }
    } finally {
      if (identical(_jobs[job.key], job)) {
        _jobs.remove(job.key);
      }
    }
  }

  LyricsLookupResult? _readCached(String key) {
    final rows = _db.select(
      'SELECT status, synced_lrc, plain_lyrics, updated_at '
      'FROM remote_lyrics_cache WHERE cache_key = ?',
      [key],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    final status = row['status'] as String;
    final updatedAt = row['updated_at'] as int;
    if (status == 'found' || status == 'instrumental') {
      final parsed = combineTrackLyrics(
        syncedLrc: row['synced_lrc'] as String,
        plainLyrics: row['plain_lyrics'] as String,
        isInstrumental: status == 'instrumental',
        source: LyricsSource.lrclib,
      );
      if (parsed != null) {
        return LyricsLookupResult.found(parsed);
      }
      _db.execute('DELETE FROM remote_lyrics_cache WHERE cache_key = ?', [key]);
      return null;
    }
    if (status == 'not_found') {
      final age = _now().millisecondsSinceEpoch - updatedAt;
      if (age >= 0 && age < _negativeTtlMs) {
        return const LyricsLookupResult.notFound();
      }
    }
    return null;
  }

  void _persistOutcome(String key, LyricsLookupResult result) {
    if (result.status == LyricsOutcomeStatus.transientError) return;
    final nowMs = _now().millisecondsSinceEpoch;
    final lyrics = result.lyrics;
    if (result.status == LyricsOutcomeStatus.found && lyrics != null) {
      final dbStatus = lyrics.isInstrumental ? 'instrumental' : 'found';
      final syncedSerialized = lyrics.syncedLines.isEmpty
          ? ''
          : _serializeLrc(lyrics.syncedLines);
      _db.execute(
        '''
        INSERT INTO remote_lyrics_cache (
          cache_key, status, provider, synced_lrc, plain_lyrics, updated_at
        )
        VALUES (?, ?, 'lrclib', ?, ?, ?)
        ON CONFLICT(cache_key) DO UPDATE SET
          status = excluded.status,
          provider = excluded.provider,
          synced_lrc = excluded.synced_lrc,
          plain_lyrics = excluded.plain_lyrics,
          updated_at = excluded.updated_at
        ''',
        [key, dbStatus, syncedSerialized, lyrics.plainText, nowMs],
      );
      return;
    }
    _db.execute(
      '''
      INSERT INTO remote_lyrics_cache (
        cache_key, status, provider, synced_lrc, plain_lyrics, updated_at
      )
      VALUES (?, 'not_found', '', '', '', ?)
      ON CONFLICT(cache_key) DO UPDATE SET
        status = 'not_found',
        provider = '',
        synced_lrc = '',
        plain_lyrics = '',
        updated_at = excluded.updated_at
      ''',
      [key, nowMs],
    );
  }

  Future<LyricsLookupResult> _fetchFromLrclib({
    required _LyricsJob job,
    required String title,
    required String artist,
    required String album,
    required Duration duration,
  }) async {
    if (_disposed || job.allCancelled) {
      return const LyricsLookupResult.notFound();
    }

    var hadTransient = false;

    // 1. Exact lookup via /api/get when both title and artist are available.
    if (title.isNotEmpty && artist.isNotEmpty) {
      final params = <String, String>{
        'track_name': title,
        'artist_name': artist,
        if (album.isNotEmpty) 'album_name': album,
        if (duration.inSeconds > 0) 'duration': duration.inSeconds.toString(),
      };
      final uri = Uri.https('lrclib.net', '/api/get', params);
      final res = await _httpGet(uri);
      if (_disposed || job.allCancelled) {
        return const LyricsLookupResult.notFound();
      }
      if (res == null || res.statusCode == 429 || res.statusCode >= 500) {
        hadTransient = true;
      } else if (res.statusCode == 200) {
        final decoded = _decodeJsonMap(res.body);
        if (decoded != null) {
          final parsed = _recordToLyrics(decoded);
          if (parsed != null) {
            return LyricsLookupResult.found(parsed);
          }
        }
      }
    }

    // 2. Fallback search with structured track_name + artist_name (+ optional q).
    final searchQueries = <Map<String, String>>[
      if (title.isNotEmpty)
        {
          'track_name': title,
          if (artist.isNotEmpty) 'artist_name': artist,
          if (album.isNotEmpty) 'album_name': album,
        },
      if (artist.isNotEmpty && title.isNotEmpty) {'q': '$artist $title'},
    ];

    for (final query in searchQueries) {
      if (_disposed || job.allCancelled) {
        return const LyricsLookupResult.notFound();
      }
      final uri = Uri.https('lrclib.net', '/api/search', query);
      final res = await _httpGet(uri);
      if (_disposed || job.allCancelled) {
        return const LyricsLookupResult.notFound();
      }
      if (res == null || res.statusCode == 429 || res.statusCode >= 500) {
        hadTransient = true;
        continue;
      }
      if (res.statusCode != 200) continue;

      final records = _decodeJsonList(res.body);
      if (records.isEmpty) continue;

      final best = _pickBestSearchMatch(
        records,
        wantedArtist: artist,
        wantedTitle: title,
        wantedAlbum: album,
        duration: duration,
      );
      if (best != null) {
        return LyricsLookupResult.found(best);
      }
    }

    return hadTransient
        ? const LyricsLookupResult.transientError()
        : const LyricsLookupResult.notFound();
  }

  static TrackLyrics? _recordToLyrics(Map<String, Object?> record) {
    final synced = record['syncedLyrics'] as String?;
    final plain = record['plainLyrics'] as String?;
    final instrumental = record['instrumental'] == true;
    return combineTrackLyrics(
      syncedLrc: synced,
      plainLyrics: plain,
      isInstrumental: instrumental,
      source: LyricsSource.lrclib,
    );
  }

  static TrackLyrics? _pickBestSearchMatch(
    List<Map<String, Object?>> records, {
    required String wantedArtist,
    required String wantedTitle,
    required String wantedAlbum,
    required Duration duration,
  }) {
    TrackLyrics? bestLyrics;
    var bestScore = -1;
    final targetSec = duration.inSeconds;

    for (final record in records) {
      final parsed = _recordToLyrics(record);
      if (parsed == null) continue;

      final gotTitle = (record['trackName'] ?? record['name']) as String? ?? '';
      final gotArtist = record['artistName'] as String? ?? '';
      final gotAlbum = record['albumName'] as String? ?? '';

      final metaScore = scoreRemoteCandidate(
        wantedArtist: wantedArtist,
        wantedTitle: wantedTitle,
        wantedAlbum: wantedAlbum,
        gotArtist: gotArtist,
        gotTitle: gotTitle,
        gotAlbum: gotAlbum,
      );
      if (metaScore <= 0) continue;

      var totalScore = metaScore * 2;
      final rawDuration = record['duration'];
      if (targetSec > 0 && rawDuration is num && rawDuration > 0) {
        final diff = (rawDuration.round() - targetSec).abs();
        if (diff > 20) continue;
        if (diff <= 2) {
          totalScore += 6;
        } else if (diff <= 6) {
          totalScore += 3;
        } else if (diff <= 12) {
          totalScore += 1;
        }
      }

      if (parsed.isSynced) {
        totalScore += 10;
      } else if (parsed.hasText) {
        totalScore += 3;
      }

      if (totalScore > bestScore) {
        bestScore = totalScore;
        bestLyrics = parsed;
      }
    }
    return bestLyrics;
  }

  static Map<String, Object?>? _decodeJsonMap(List<int> body) {
    try {
      final decoded = jsonDecode(utf8.decode(body, allowMalformed: true));
      return decoded is Map<String, Object?> ? decoded : null;
    } on FormatException {
      return null;
    }
  }

  static List<Map<String, Object?>> _decodeJsonList(List<int> body) {
    try {
      final decoded = jsonDecode(utf8.decode(body, allowMalformed: true));
      if (decoded is! List) return const [];
      return [
        for (final item in decoded)
          if (item is Map<String, Object?>) item,
      ];
    } on FormatException {
      return const [];
    }
  }

  static String _serializeLrc(List<LrcLine> lines) {
    final buffer = StringBuffer();
    for (final line in lines) {
      final totalMs = line.timestamp.inMilliseconds;
      final minutes = (totalMs ~/ 60000).toString().padLeft(2, '0');
      final seconds = ((totalMs % 60000) ~/ 1000).toString().padLeft(2, '0');
      final millis = (totalMs % 1000).toString().padLeft(3, '0');
      buffer.writeln('[$minutes:$seconds.$millis]${line.text}');
    }
    return buffer.toString();
  }

  static String? buildCacheKey({
    required String title,
    required String artist,
    required String album,
  }) {
    final split = splitCommaMetadata(title: title, artist: artist);
    final normArtist = normalizeRemoteKeyPart(
      cleanRemoteTerm(split.artist, isPlaceholder: isPlaceholderArtist),
    );
    final normTitle = normalizeRemoteKeyPart(
      cleanRemoteTerm(split.title, isPlaceholder: isPlaceholderTitle),
    );
    final normAlbum = normalizeRemoteKeyPart(
      cleanRemoteTerm(album, isPlaceholder: isPlaceholderAlbum),
    );
    if (normTitle.isEmpty) return null;
    return 'lyrics|$normArtist|$normTitle|$normAlbum';
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final job in _jobs.values) {
      if (!job.completer.isCompleted) {
        job.completer.complete(const LyricsLookupResult.notFound());
      }
    }
    _jobs.clear();
    _http.dispose();
  }
}
