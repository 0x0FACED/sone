import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';

typedef RemoteHttpGet =
    Future<({int statusCode, Uint8List body})?> Function(Uri uri);

final class _RemoteJob {
  _RemoteJob({required this.key, required this.priority});

  final String key;
  final Completer<Uint8List?> completer = Completer<Uint8List?>();
  final List<bool Function()> cancelChecks = [];
  bool hasUncheckedWatcher = false;
  bool priority;

  bool get allCancelled =>
      !hasUncheckedWatcher &&
      cancelChecks.isNotEmpty &&
      cancelChecks.every((check) => check());
}

/// Metadata-based remote cover art lookup with multi-source fallback and disk cache.
final class RemoteArtworkStore {
  RemoteArtworkStore({
    required Database db,
    required Directory cacheDir,
    bool networkEnabled = true,
    List<RemoteArtworkSource>? sources,
    RemoteHttpGet? httpGet,
    DateTime Function()? now,
  }) : _db = db,
       _cacheDir = cacheDir,
       _networkEnabled = networkEnabled,
       _now = now ?? DateTime.now {
    _httpGet = httpGet ?? _defaultHttpGet;
    _sources =
        sources ??
        [
          ItunesArtworkSource(_httpGet),
          DeezerArtworkSource(_httpGet),
          MusicBrainzArtworkSource(_httpGet, now: _now),
        ];
    ensureSchema();
  }

  static const _maxConcurrent = 4;
  static const _maxCachedFiles = 600;
  static const _negativeTtlMs = 14 * 24 * 60 * 60 * 1000;
  static const _maxImageBytes = 5 * 1024 * 1024;
  static const _minImageBytes = 256;

  final Database _db;
  final Directory _cacheDir;
  final bool _networkEnabled;
  final DateTime Function() _now;
  late final RemoteHttpGet _httpGet;
  late final List<RemoteArtworkSource> _sources;

  HttpClient? _client;
  bool _disposed = false;
  int _running = 0;
  final _foundPaths = <String, String>{};
  final _notFoundUpdatedAt = <String, int>{};
  final _jobs = <String, _RemoteJob>{};
  final _slotQueue = Queue<({Completer<void> ready, _RemoteJob job})>();

  void ensureSchema() {
    _db.execute('''
      CREATE TABLE IF NOT EXISTS remote_artwork_cache (
        cache_key TEXT PRIMARY KEY,
        file_path TEXT NOT NULL,
        status TEXT NOT NULL,
        provider TEXT NOT NULL,
        updated_at INTEGER NOT NULL
      );
    ''');
    _foundPaths.clear();
    _notFoundUpdatedAt.clear();
    final rows = _db.select(
      'SELECT cache_key, file_path, status, updated_at FROM remote_artwork_cache',
    );
    for (final row in rows) {
      final key = row['cache_key'] as String;
      final status = row['status'] as String;
      final filePath = row['file_path'] as String;
      final updatedAt = row['updated_at'] as int;
      if (status == 'found' && filePath.isNotEmpty) {
        _foundPaths[key] = filePath;
      } else if (status == 'not_found') {
        _notFoundUpdatedAt[key] = updatedAt;
      }
    }
  }

  /// Reads already-cached remote artwork from disk without issuing network calls.
  Future<Uint8List?> readCached({
    required String title,
    required String artist,
    required String album,
  }) async {
    if (_disposed) return null;
    final key = buildCacheKey(title: title, artist: artist, album: album);
    if (key == null) return null;
    return _readFoundFile(key);
  }

  /// Resolves cached or remote cover bytes for a track missing embedded art.
  ///
  /// Returns `null` if metadata is insufficient, no source matches, or network
  /// lookup is disallowed and nothing is cached on disk yet.
  Future<Uint8List?> resolve({
    required String title,
    required String artist,
    required String album,
    required bool allowNetwork,
    bool priority = false,
    bool Function()? isCancelled,
  }) {
    if (_disposed) return Future.value();
    final split = _splitCommaMetadata(title: title, artist: artist);
    final key = buildCacheKey(
      title: split.title,
      artist: split.artist,
      album: album,
    );
    if (key == null) return Future.value();

    final existing = _jobs[key];
    if (existing != null) {
      if (isCancelled == null) {
        existing.hasUncheckedWatcher = true;
      } else {
        existing.cancelChecks.add(isCancelled);
      }
      if (priority && !existing.priority) {
        existing.priority = true;
        _promoteQueuedJob(existing);
      }
      return existing.completer.future;
    }

    final job = _RemoteJob(key: key, priority: priority);
    if (isCancelled == null) {
      job.hasUncheckedWatcher = true;
    } else {
      job.cancelChecks.add(isCancelled);
    }
    _jobs[key] = job;
    unawaited(
      _runJob(
        job: job,
        title: _cleanTerm(split.title, isPlaceholder: _isPlaceholderTitle),
        artist: _cleanTerm(split.artist, isPlaceholder: _isPlaceholderArtist),
        album: _cleanTerm(album, isPlaceholder: _isPlaceholderAlbum),
        allowNetwork: allowNetwork && _networkEnabled,
      ),
    );
    return job.completer.future;
  }

  void _promoteQueuedJob(_RemoteJob job) {
    ({Completer<void> ready, _RemoteJob job})? match;
    for (final entry in _slotQueue) {
      if (identical(entry.job, job)) {
        match = entry;
        break;
      }
    }
    if (match != null && _slotQueue.remove(match)) {
      _slotQueue.addFirst(match);
    }
  }

  Future<void> _runJob({
    required _RemoteJob job,
    required String title,
    required String artist,
    required String album,
    required bool allowNetwork,
  }) async {
    try {
      final result = await _resolveInternal(
        job: job,
        title: title,
        artist: artist,
        album: album,
        allowNetwork: allowNetwork,
      );
      if (!job.completer.isCompleted) {
        job.completer.complete(result);
      }
    } catch (_) {
      if (!job.completer.isCompleted) {
        job.completer.complete(null);
      }
    } finally {
      if (identical(_jobs[job.key], job)) {
        _jobs.remove(job.key);
      }
    }
  }

  Future<Uint8List?> _readFoundFile(String key) async {
    final cachedFilePath = _foundPaths[key];
    if (cachedFilePath == null) return null;
    final file = File(cachedFilePath);
    if (await file.exists()) {
      try {
        final bytes = await file.readAsBytes();
        if (isValidImageBytes(bytes)) return bytes;
      } on FileSystemException {
        // Fall through to refresh corrupt/unreadable cache entry.
      }
    }
    if (_disposed) return null;
    _foundPaths.remove(key);
    _db.execute('DELETE FROM remote_artwork_cache WHERE cache_key = ?', [key]);
    return null;
  }

  Future<Uint8List?> _resolveInternal({
    required _RemoteJob job,
    required String title,
    required String artist,
    required String album,
    required bool allowNetwork,
  }) async {
    final key = job.key;
    if (_disposed) return null;
    final cachedBytes = await _readFoundFile(key);
    if (cachedBytes != null) return cachedBytes;
    if (_disposed) return null;
    if (_notFoundUpdatedAt[key] case final updatedAt?) {
      final age = _now().millisecondsSinceEpoch - updatedAt;
      if (age >= 0 && age < _negativeTtlMs) {
        return null;
      }
      _notFoundUpdatedAt.remove(key);
    }

    if (!allowNetwork || _disposed || job.allCancelled) return null;

    final acquired = await _acquireSlot(job);
    if (!acquired) return null;
    try {
      if (_disposed || job.allCancelled) return null;
      var hadTransientFailure = false;
      for (final source in _sources) {
        if (_disposed || job.allCancelled) return null;
        final result = await source.fetch(
          title: title,
          artist: artist,
          album: album,
        );
        if (result.transientError) {
          hadTransientFailure = true;
          continue;
        }
        final bytes = result.bytes;
        if (bytes != null && isValidImageBytes(bytes)) {
          await _storeFound(key, source.name, bytes);
          return bytes;
        }
      }
      if (!hadTransientFailure && !_disposed && !job.allCancelled) {
        final nowMs = _now().millisecondsSinceEpoch;
        _notFoundUpdatedAt[key] = nowMs;
        _db.execute(
          '''
          INSERT INTO remote_artwork_cache (cache_key, file_path, status, provider, updated_at)
          VALUES (?, '', 'not_found', '', ?)
          ON CONFLICT(cache_key) DO UPDATE SET
            file_path = '',
            status = 'not_found',
            provider = '',
            updated_at = excluded.updated_at
          ''',
          [key, nowMs],
        );
      }
      return null;
    } finally {
      _releaseSlot();
    }
  }

  Future<void> _storeFound(String key, String provider, Uint8List bytes) async {
    if (_disposed) return;
    await _cacheDir.create(recursive: true);
    final fileName = '${_fnv1a64Hex(key)}.img';
    final targetPath = '${_cacheDir.path}${Platform.pathSeparator}$fileName';
    final tmpFile = File('$targetPath.tmp');
    await tmpFile.writeAsBytes(bytes);
    await tmpFile.rename(targetPath);
    if (_disposed) return;
    _foundPaths[key] = targetPath;
    _notFoundUpdatedAt.remove(key);
    _db.execute(
      '''
      INSERT INTO remote_artwork_cache (cache_key, file_path, status, provider, updated_at)
      VALUES (?, ?, 'found', ?, ?)
      ON CONFLICT(cache_key) DO UPDATE SET
        file_path = excluded.file_path,
        status = 'found',
        provider = excluded.provider,
        updated_at = excluded.updated_at
      ''',
      [key, targetPath, provider, _now().millisecondsSinceEpoch],
    );
    _trimCacheIfNeeded();
  }

  void _trimCacheIfNeeded() {
    final countRow = _db.select(
      "SELECT COUNT(*) AS cnt FROM remote_artwork_cache WHERE status = 'found'",
    );
    final count = (countRow.first['cnt'] as int?) ?? 0;
    if (count <= _maxCachedFiles) return;
    final excess = count - _maxCachedFiles;
    final stale = _db.select(
      "SELECT cache_key, file_path FROM remote_artwork_cache WHERE status = 'found' ORDER BY updated_at ASC LIMIT ?",
      [excess],
    );
    for (final row in stale) {
      final path = row['file_path'] as String;
      if (path.isNotEmpty) {
        try {
          File(path).deleteSync();
        } on FileSystemException {
          // Ignore already removed cache files.
        }
      }
      final staleKey = row['cache_key'] as String;
      _foundPaths.remove(staleKey);
      _db.execute('DELETE FROM remote_artwork_cache WHERE cache_key = ?', [
        staleKey,
      ]);
    }
  }

  Future<bool> _acquireSlot(_RemoteJob job) async {
    if (_running < _maxConcurrent) {
      _running++;
      return true;
    }
    final entry = (ready: Completer<void>(), job: job);
    if (job.priority) {
      _slotQueue.addFirst(entry);
    } else {
      _slotQueue.addLast(entry);
    }
    await entry.ready.future;
    return !_disposed && !job.allCancelled;
  }

  void _releaseSlot() {
    while (_slotQueue.isNotEmpty) {
      final next = _slotQueue.removeFirst();
      if (_disposed || next.job.allCancelled) {
        if (!next.ready.isCompleted) next.ready.complete();
        continue;
      }
      if (!next.ready.isCompleted) next.ready.complete();
      return;
    }
    if (_running > 0) {
      _running--;
    }
  }

  Future<({int statusCode, Uint8List body})?> _defaultHttpGet(Uri uri) async {
    if (_disposed) return null;
    final client = _client ??= HttpClient()
      ..connectionTimeout = const Duration(seconds: 4)
      ..idleTimeout = const Duration(seconds: 10);
    try {
      final request = await client
          .getUrl(uri)
          .timeout(const Duration(seconds: 4));
      request.headers.set(HttpHeaders.userAgentHeader, 'Sone/1.0.1');
      request.headers.set(HttpHeaders.acceptHeader, 'application/json,image/*');
      final response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(const Duration(seconds: 5))) {
        if (builder.length + chunk.length > _maxImageBytes) {
          return null;
        }
        builder.add(chunk);
      }
      return (statusCode: response.statusCode, body: builder.takeBytes());
    } on Object {
      return null;
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    while (_slotQueue.isNotEmpty) {
      final entry = _slotQueue.removeFirst();
      if (!entry.ready.isCompleted) entry.ready.complete();
    }
    _client?.close(force: true);
    _client = null;
  }

  static ({String title, String artist}) _splitCommaMetadata({
    required String title,
    required String artist,
  }) {
    if (artist.trim().isNotEmpty) return (title: title, artist: artist);
    final comma = title.indexOf(',');
    if (comma > 0 &&
        comma + 1 < title.length &&
        title.indexOf(',', comma + 1) < 0) {
      final left = title.substring(0, comma).trim();
      final right = title.substring(comma + 1).trim();
      if (left.isNotEmpty && right.isNotEmpty) {
        return (title: right, artist: left);
      }
    }
    return (title: title, artist: artist);
  }

  static String? buildCacheKey({
    required String title,
    required String artist,
    required String album,
  }) {
    final split = _splitCommaMetadata(title: title, artist: artist);
    final normArtist = _normalizeKeyPart(
      _cleanTerm(split.artist, isPlaceholder: _isPlaceholderArtist),
    );
    final normAlbum = _normalizeKeyPart(
      _cleanTerm(album, isPlaceholder: _isPlaceholderAlbum),
    );
    final normTitle = _normalizeKeyPart(
      _cleanTerm(split.title, isPlaceholder: _isPlaceholderTitle),
    );
    if (normAlbum.isNotEmpty) {
      return 'album|$normArtist|$normAlbum';
    }
    if (normTitle.isNotEmpty) {
      return 'track|$normArtist|$normTitle';
    }
    if (normArtist.isNotEmpty) {
      return 'artist|$normArtist';
    }
    return null;
  }

  static bool isValidImageBytes(Uint8List bytes) {
    if (bytes.length < _minImageBytes || bytes.length > _maxImageBytes) {
      return false;
    }
    // JPEG: FF D8 FF
    if (bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) return true;
    // PNG: 89 50 4E 47
    if (bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return true;
    }
    // WEBP: RIFF....WEBP
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return true;
    }
    return false;
  }
}

final class ArtworkFetchResult {
  const ArtworkFetchResult.found(this.bytes) : transientError = false;
  const ArtworkFetchResult.notFound() : bytes = null, transientError = false;
  const ArtworkFetchResult.transientError()
    : bytes = null,
      transientError = true;

  final Uint8List? bytes;
  final bool transientError;
}

abstract interface class RemoteArtworkSource {
  String get name;

  Future<ArtworkFetchResult> fetch({
    required String title,
    required String artist,
    required String album,
  });
}

/// Method 1: iTunes Search API (fast CDN, strong international & RU coverage).
final class ItunesArtworkSource implements RemoteArtworkSource {
  const ItunesArtworkSource(this._httpGet);

  final RemoteHttpGet _httpGet;

  @override
  String get name => 'itunes';

  @override
  Future<ArtworkFetchResult> fetch({
    required String title,
    required String artist,
    required String album,
  }) async {
    final query = _buildSearchQuery(title: title, artist: artist, album: album);
    if (query.isEmpty) return const ArtworkFetchResult.notFound();
    final entity = album.isNotEmpty
        ? 'album'
        : (title.isNotEmpty ? 'song' : 'musicArtist');
    final uri = Uri.https('itunes.apple.com', '/search', {
      'term': query,
      'media': 'music',
      'entity': entity,
      'limit': '5',
    });
    final res = await _httpGet(uri);
    if (res == null) return const ArtworkFetchResult.transientError();
    if (res.statusCode == 429 || res.statusCode >= 500) {
      return const ArtworkFetchResult.transientError();
    }
    if (res.statusCode != 200) return const ArtworkFetchResult.notFound();

    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(res.body));
    } on FormatException {
      return const ArtworkFetchResult.notFound();
    }
    if (decoded is! Map<String, Object?>) {
      return const ArtworkFetchResult.notFound();
    }
    final results = decoded['results'];
    if (results is! List || results.isEmpty) {
      return const ArtworkFetchResult.notFound();
    }

    String? bestUrl;
    var bestScore = -1;
    for (final raw in results) {
      if (raw is! Map<String, Object?>) continue;
      final artUrl = (raw['artworkUrl100'] ?? raw['artworkUrl60']) as String?;
      if (artUrl == null || artUrl.isEmpty) continue;
      final score = _scoreCandidate(
        wantedArtist: artist,
        wantedTitle: title,
        wantedAlbum: album,
        gotArtist: raw['artistName'] as String? ?? '',
        gotTitle: raw['trackName'] as String? ?? '',
        gotAlbum: raw['collectionName'] as String? ?? '',
      );
      if (score > bestScore) {
        bestScore = score;
        bestUrl = artUrl;
      }
    }
    if (bestUrl == null || bestScore <= 0) {
      return const ArtworkFetchResult.notFound();
    }
    final hiResUrl = bestUrl
        .replaceAll('100x100bb', '600x600bb')
        .replaceAll('60x60bb', '600x600bb');
    final imageUri = Uri.tryParse(hiResUrl);
    if (imageUri == null) return const ArtworkFetchResult.notFound();
    final imgRes = await _httpGet(imageUri);
    if (imgRes == null) return const ArtworkFetchResult.transientError();
    if (imgRes.statusCode != 200) return const ArtworkFetchResult.notFound();
    return ArtworkFetchResult.found(imgRes.body);
  }
}

/// Method 2: Deezer public search API fallback.
final class DeezerArtworkSource implements RemoteArtworkSource {
  const DeezerArtworkSource(this._httpGet);

  final RemoteHttpGet _httpGet;

  @override
  String get name => 'deezer';

  @override
  Future<ArtworkFetchResult> fetch({
    required String title,
    required String artist,
    required String album,
  }) async {
    final query = _buildSearchQuery(title: title, artist: artist, album: album);
    if (query.isEmpty) return const ArtworkFetchResult.notFound();
    final path = album.isNotEmpty && title.isEmpty
        ? '/search/album'
        : '/search';
    final uri = Uri.https('api.deezer.com', path, {'q': query, 'limit': '5'});
    final res = await _httpGet(uri);
    if (res == null) return const ArtworkFetchResult.transientError();
    if (res.statusCode == 429 || res.statusCode >= 500) {
      return const ArtworkFetchResult.transientError();
    }
    if (res.statusCode != 200) return const ArtworkFetchResult.notFound();

    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(res.body));
    } on FormatException {
      return const ArtworkFetchResult.notFound();
    }
    if (decoded is! Map<String, Object?>) {
      return const ArtworkFetchResult.notFound();
    }
    final data = decoded['data'];
    if (data is! List || data.isEmpty) {
      return const ArtworkFetchResult.notFound();
    }

    String? bestUrl;
    var bestScore = -1;
    for (final raw in data) {
      if (raw is! Map<String, Object?>) continue;
      final albumObj = raw['album'];
      final coverMap = albumObj is Map<String, Object?> ? albumObj : raw;
      final url =
          (coverMap['cover_xl'] ??
                  coverMap['cover_big'] ??
                  coverMap['cover_medium'])
              as String?;
      if (url == null || url.isEmpty) continue;
      final artistObj = raw['artist'];
      final gotArtist = artistObj is Map<String, Object?>
          ? (artistObj['name'] as String? ?? '')
          : '';
      final gotAlbum = albumObj is Map<String, Object?>
          ? (albumObj['title'] as String? ?? '')
          : (raw['title'] as String? ?? '');
      final gotTitle = raw['title'] as String? ?? '';
      final score = _scoreCandidate(
        wantedArtist: artist,
        wantedTitle: title,
        wantedAlbum: album,
        gotArtist: gotArtist,
        gotTitle: gotTitle,
        gotAlbum: gotAlbum,
      );
      if (score > bestScore) {
        bestScore = score;
        bestUrl = url;
      }
    }
    if (bestUrl == null || bestScore <= 0) {
      return const ArtworkFetchResult.notFound();
    }
    final imageUri = Uri.tryParse(bestUrl);
    if (imageUri == null) return const ArtworkFetchResult.notFound();
    final imgRes = await _httpGet(imageUri);
    if (imgRes == null) return const ArtworkFetchResult.transientError();
    if (imgRes.statusCode != 200) return const ArtworkFetchResult.notFound();
    return ArtworkFetchResult.found(imgRes.body);
  }
}

/// Method 3: MusicBrainz release lookup + Cover Art Archive front cover.
final class MusicBrainzArtworkSource implements RemoteArtworkSource {
  MusicBrainzArtworkSource(this._httpGet, {DateTime Function()? now})
    : _now = now ?? DateTime.now;

  static const _minSpacing = Duration(milliseconds: 1100);
  final RemoteHttpGet _httpGet;
  final DateTime Function() _now;
  DateTime? _lastRequestAt;

  @override
  String get name => 'coverartarchive';

  Future<void> _throttle() async {
    final last = _lastRequestAt;
    if (last != null) {
      final elapsed = _now().difference(last);
      if (elapsed < _minSpacing) {
        await Future<void>.delayed(_minSpacing - elapsed);
      }
    }
    _lastRequestAt = _now();
  }

  @override
  Future<ArtworkFetchResult> fetch({
    required String title,
    required String artist,
    required String album,
  }) async {
    final clauses = <String>[
      if (artist.isNotEmpty) 'artist:"${_escapeLucene(artist)}"',
      if (album.isNotEmpty)
        'release:"${_escapeLucene(album)}"'
      else if (title.isNotEmpty)
        'recording:"${_escapeLucene(title)}"',
    ];
    if (clauses.isEmpty) return const ArtworkFetchResult.notFound();

    await _throttle();
    final useReleaseEndpoint = album.isNotEmpty || title.isEmpty;
    final endpoint = useReleaseEndpoint ? '/ws/2/release/' : '/ws/2/recording/';
    final uri = Uri.https('musicbrainz.org', endpoint, {
      'query': clauses.join(' AND '),
      'fmt': 'json',
      'limit': '3',
    });
    final res = await _httpGet(uri);
    if (res == null) return const ArtworkFetchResult.transientError();
    if (res.statusCode == 429 || res.statusCode >= 500) {
      return const ArtworkFetchResult.transientError();
    }
    if (res.statusCode != 200) return const ArtworkFetchResult.notFound();

    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(res.body));
    } on FormatException {
      return const ArtworkFetchResult.notFound();
    }
    if (decoded is! Map<String, Object?>) {
      return const ArtworkFetchResult.notFound();
    }

    final releaseIds = <String>[];
    if (useReleaseEndpoint) {
      final releases = decoded['releases'];
      if (releases is List) {
        for (final rel in releases) {
          if (rel is Map<String, Object?> && rel['id'] is String) {
            releaseIds.add(rel['id']! as String);
          }
        }
      }
    } else {
      final recordings = decoded['recordings'];
      if (recordings is List) {
        for (final rec in recordings) {
          if (rec is! Map<String, Object?>) continue;
          final releases = rec['releases'];
          if (releases is! List) continue;
          for (final rel in releases) {
            if (rel is Map<String, Object?> && rel['id'] is String) {
              releaseIds.add(rel['id']! as String);
            }
          }
        }
      }
    }

    for (final mbid in releaseIds.take(1)) {
      final artUri = Uri.https(
        'coverartarchive.org',
        '/release/$mbid/front-500',
      );
      final imgRes = await _httpGet(artUri);
      if (imgRes == null) return const ArtworkFetchResult.transientError();
      if (imgRes.statusCode == 200) {
        return ArtworkFetchResult.found(imgRes.body);
      }
    }
    return const ArtworkFetchResult.notFound();
  }

  static String _escapeLucene(String input) =>
      input.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
}

final _audioExtPattern = RegExp(
  r'\.(mp3|flac|wav|m4a|aac|ogg|opus)$',
  caseSensitive: false,
);
final _trackPrefixPattern = RegExp(r'^\d{1,3}[\s._-]+');
final _duplicateSuffixPattern = RegExp(r'\s*\(\d+\)\s*$');
final _bracketNoisePattern = RegExp(
  r'[\[(](official\s*(video|audio|music\s*video|lyric\s*video)?|lyrics?|audio|hd|hq|320\s*kbps|flac|original\s*mix|radio\s*edit|explicit|remastered(\s*\d{4})?)[\])]',
  caseSensitive: false,
);
final _featPattern = RegExp(
  r'\s+[\[(]?(feat\.?|ft\.?|featuring)\s+[^)\]]+[\])]?',
  caseSensitive: false,
);
final _whitespacePattern = RegExp(r'\s+');
final _nonWordPattern = RegExp(r'[^\p{L}\p{N}\s]+', unicode: true);

bool _isPlaceholderTitle(String lower) =>
    lower.isEmpty ||
    lower == 'untitled' ||
    lower == 'untitled track' ||
    lower == 'трек без названия' ||
    lower == 'track';

bool _isPlaceholderArtist(String lower) =>
    lower.isEmpty ||
    lower == 'unknown' ||
    lower == 'unknown artist' ||
    lower == 'неизвестный исполнитель' ||
    lower == 'various artists';

bool _isPlaceholderAlbum(String lower) =>
    lower.isEmpty ||
    lower == 'no album' ||
    lower == 'unknown album' ||
    lower == 'без альбома';

String _cleanTerm(String raw, {required bool Function(String) isPlaceholder}) {
  var value = raw.trim();
  if (value.isEmpty) return '';
  value = value.replaceAll(_audioExtPattern, '');
  value = value.replaceAll(_duplicateSuffixPattern, '');
  value = value.replaceAll(_bracketNoisePattern, ' ');
  value = value.replaceAll(_featPattern, ' ');
  value = value.replaceAll(_trackPrefixPattern, '');
  value = value.replaceAll(_whitespacePattern, ' ').trim();
  if (isPlaceholder(value.toLowerCase())) return '';
  return value;
}

String _normalizeKeyPart(String cleaned) => cleaned
    .toLowerCase()
    .replaceAll(_nonWordPattern, ' ')
    .replaceAll(_whitespacePattern, ' ')
    .trim();

String _buildSearchQuery({
  required String title,
  required String artist,
  required String album,
}) {
  final parts = <String>[
    if (artist.isNotEmpty) artist,
    if (album.isNotEmpty) album else if (title.isNotEmpty) title,
  ];
  return parts.join(' ').trim();
}

int _scoreCandidate({
  required String wantedArtist,
  required String wantedTitle,
  required String wantedAlbum,
  required String gotArtist,
  required String gotTitle,
  required String gotAlbum,
}) {
  final wa = _normalizeKeyPart(wantedArtist);
  final wt = _normalizeKeyPart(wantedTitle);
  final wal = _normalizeKeyPart(wantedAlbum);
  final ga = _normalizeKeyPart(gotArtist);
  final gt = _normalizeKeyPart(gotTitle);
  final gal = _normalizeKeyPart(gotAlbum);

  var score = 0;
  if (wa.isNotEmpty && ga.isNotEmpty) {
    if (ga == wa) {
      score += 4;
    } else if (ga.contains(wa) || wa.contains(ga)) {
      score += 2;
    } else {
      return 0;
    }
  }
  if (wal.isNotEmpty && gal.isNotEmpty) {
    if (gal == wal) {
      score += 4;
    } else if (gal.contains(wal) || wal.contains(gal)) {
      score += 2;
    }
  }
  if (wt.isNotEmpty && gt.isNotEmpty) {
    if (gt == wt) {
      score += 4;
    } else if (gt.contains(wt) || wt.contains(gt)) {
      score += 2;
    }
  }
  if (score == 0 && wa.isEmpty && wt.isEmpty && wal.isEmpty) return 0;
  return score == 0 ? 1 : score;
}

String _fnv1a64Hex(String input) {
  var hash = 0xcbf29ce484222325;
  for (final byte in utf8.encode(input)) {
    hash ^= byte;
    hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
  }
  return hash.toRadixString(16).padLeft(16, '0');
}
