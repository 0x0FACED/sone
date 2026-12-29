import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../local/audio_metadata.dart' show isSupportedAudioPath;
import '../network_proxy.dart';

enum ExternalSearchSource {
  youtube,
  soundcloud;

  static ExternalSearchSource? fromUrl(String query) {
    final uri = Uri.tryParse(query.trim());
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return null;
    }
    final host = uri.host;
    bool matches(String domain) => host == domain || host.endsWith('.$domain');
    if (matches('youtube.com') ||
        matches('youtu.be') ||
        matches('youtube-nocookie.com')) {
      return youtube;
    }
    if (matches('soundcloud.com')) return soundcloud;
    return null;
  }
}

/// Progress phases reported while fetching audio.
enum ExternalDownloadPhase { resolving, downloading, converting }

/// One search or URL lookup result returned by [ExternalDiscoveryClient].
@immutable
final class ExternalTrackResult {
  const ExternalTrackResult({
    required this.id,
    required this.title,
    required this.artist,
    required this.duration,
    required this.webpageUrl,
    required this.source,
    this.thumbnailUrl,
  });

  final String id;
  final String title;
  final String artist;
  final Duration duration;
  final String webpageUrl;
  final ExternalSearchSource source;
  final String? thumbnailUrl;

  @override
  bool operator ==(Object other) =>
      other is ExternalTrackResult &&
      other.id == id &&
      other.title == title &&
      other.artist == artist &&
      other.duration == duration &&
      other.webpageUrl == webpageUrl &&
      other.source == source &&
      other.thumbnailUrl == thumbnailUrl;

  @override
  int get hashCode => Object.hash(
    id,
    title,
    artist,
    duration,
    webpageUrl,
    source,
    thumbnailUrl,
  );
}

/// Live progress snapshot during an external download.
@immutable
final class ExternalDownloadProgress {
  const ExternalDownloadProgress({required this.phase, this.fraction});

  final ExternalDownloadPhase phase;
  final double? fraction;
}

/// Exception thrown when external search or download cannot proceed.
final class ExternalDiscoveryException implements Exception {
  const ExternalDiscoveryException(
    this.message, {
    this.isMissingBinary = false,
    this.canFallback = false,
  });

  final String message;
  final bool isMissingBinary;

  /// Only extractor/transport failures qualify, never input, disk or cancellation errors.
  final bool canFallback;

  @override
  String toString() => message;
}

/// External track search and download capability kept outside UI widgets.
abstract interface class ExternalDiscoveryClient {
  bool get isSupported;

  Set<ExternalSearchSource> get supportedSources;

  Future<bool> checkAvailable({
    required ExternalSearchSource source,
    String? customBinaryPath,
  });

  Future<List<ExternalTrackResult>> search(
    String query, {
    required ExternalSearchSource source,
    int limit = 15,
    String? customBinaryPath,
    Uri? proxyUri,
    bool Function()? isCancelled,
  });

  Future<String> downloadToDirectory(
    ExternalTrackResult item, {
    required Directory targetDirectory,
    required bool savePermanent,
    String? customBinaryPath,
    Uri? proxyUri,
    void Function(ExternalDownloadProgress progress)? onProgress,
    bool Function()? isCancelled,
  });

  void dispose();
}

/// Desktop discovery adapter executing the user's installed `yt-dlp` binary.
final class YtDlpDiscoveryClient implements ExternalDiscoveryClient {
  YtDlpDiscoveryClient({
    bool? isDesktopOverride,
    Map<String, String>? environment,
  }) : _isDesktopOverride = isDesktopOverride,
       _environment = environment;

  final bool? _isDesktopOverride;
  final Map<String, String>? _environment;
  final Set<Process> _activeProcesses = <Process>{};
  bool _disposed = false;

  @override
  bool get isSupported =>
      _isDesktopOverride ??
      (Platform.isLinux || Platform.isMacOS || Platform.isWindows);

  @override
  Set<ExternalSearchSource> get supportedSources => const {
    ExternalSearchSource.youtube,
    ExternalSearchSource.soundcloud,
  };

  @override
  Future<bool> checkAvailable({
    required ExternalSearchSource source,
    String? customBinaryPath,
  }) async {
    if (_disposed || !isSupported) return false;
    return (await _resolveBinary(
          'yt-dlp',
          customPath: customBinaryPath,
          environment: _environment,
        )) !=
        null;
  }

  static Future<String?> _resolveBinary(
    String name, {
    String? customPath,
    Map<String, String>? environment,
  }) async {
    final env = environment ?? Platform.environment;
    if (customPath != null && customPath.trim().isNotEmpty) {
      final candidate = File(customPath.trim());
      if (await candidate.exists()) return candidate.path;
    }

    final sep = Platform.pathSeparator;
    final exe = Platform.isWindows ? '$name.exe' : name;
    final pathEnv = env['PATH'] ?? '';
    final pathSep = Platform.isWindows ? ';' : ':';
    for (final dir in pathEnv.split(pathSep)) {
      if (dir.isEmpty) continue;
      final file = File('$dir$sep$exe');
      if (await file.exists()) return file.path;
    }

    final home = env['HOME'] ?? env['USERPROFILE'];
    final fallbacks = <String>[
      if (home != null && home.isNotEmpty) ...[
        '$home/.local/bin/$exe',
        '$home/bin/$exe',
        if (Platform.isWindows) ...[
          '$home\\scoop\\shims\\$exe',
          '$home\\AppData\\Local\\Microsoft\\WinGet\\Links\\$exe',
        ],
      ],
      if (Platform.isMacOS) ...[
        '/opt/homebrew/bin/$exe',
        '/usr/local/bin/$exe',
      ],
      if (Platform.isLinux) ...['/usr/bin/$exe', '/usr/local/bin/$exe'],
    ];
    for (final path in fallbacks) {
      if (await File(path).exists()) return path;
    }
    return null;
  }

  /// Parses NDJSON lines emitted by `yt-dlp --dump-json`.
  @visibleForTesting
  static List<ExternalTrackResult> parseSearchOutput(
    String rawOutput,
    ExternalSearchSource fallbackSource,
  ) {
    final results = <ExternalTrackResult>[];
    final seenUrls = <String>{};
    for (final rawLine in const LineSplitter().convert(rawOutput)) {
      final line = rawLine.trim();
      if (line.isEmpty || !line.startsWith('{')) continue;
      final Object? decoded;
      try {
        decoded = jsonDecode(line);
      } on FormatException {
        continue;
      }
      if (decoded is! Map<String, Object?>) continue;

      final entryType = (decoded['_type'] as String? ?? '').toLowerCase();
      if (entryType == 'playlist') continue;

      final id = (decoded['id'] as String? ?? '').trim();
      final rawUrl =
          (decoded['webpage_url'] as String? ?? decoded['url'] as String? ?? '')
              .trim();
      final webpageUrl = _normalizeResultUrl(rawUrl, id, fallbackSource);
      if (webpageUrl.isEmpty || !seenUrls.add(webpageUrl)) continue;

      final rawTitle = (decoded['title'] as String? ?? '').trim();
      final rawTrack = (decoded['track'] as String? ?? '').trim();
      final rawArtist = (decoded['artist'] as String? ?? '').trim();
      final uploader =
          (decoded['uploader'] as String? ??
                  decoded['channel'] as String? ??
                  decoded['creator'] as String? ??
                  '')
              .trim();

      final parsed = resolveTrackAndArtist(
        rawTitle: rawTitle,
        explicitTrack: rawTrack,
        explicitArtist: rawArtist,
        uploader: uploader,
      );
      if (parsed.title.isEmpty) continue;

      final durationRaw = decoded['duration'];
      final durationSeconds = durationRaw is num && durationRaw.isFinite
          ? durationRaw.round()
          : 0;
      final duration = durationSeconds > 0
          ? Duration(seconds: durationSeconds)
          : Duration.zero;

      final extractor = (decoded['extractor_key'] ?? decoded['extractor'] ?? '')
          .toString()
          .toLowerCase();
      final source = extractor.contains('soundcloud')
          ? ExternalSearchSource.soundcloud
          : extractor.contains('youtube')
          ? ExternalSearchSource.youtube
          : fallbackSource;

      results.add(
        ExternalTrackResult(
          id: id.isNotEmpty ? '${source.name}:$id' : webpageUrl,
          title: parsed.title,
          artist: parsed.artist,
          duration: duration,
          webpageUrl: webpageUrl,
          source: source,
          thumbnailUrl: _pickThumbnail(decoded),
        ),
      );
    }
    return List.unmodifiable(results);
  }

  /// Splits `"Artist - Title"` headlines cleanly when explicit tags are absent.
  static ({String title, String artist}) resolveTrackAndArtist({
    required String rawTitle,
    required String explicitTrack,
    required String explicitArtist,
    required String uploader,
  }) {
    final cleanUploader = _cleanChannelName(uploader);
    if (explicitTrack.isNotEmpty) {
      return (
        title: explicitTrack,
        artist: explicitArtist.isNotEmpty ? explicitArtist : cleanUploader,
      );
    }
    final split = _splitDashTitle(rawTitle);
    if (split != null) {
      return (
        title: split.title,
        artist: explicitArtist.isNotEmpty ? explicitArtist : split.artist,
      );
    }
    return (
      title: rawTitle,
      artist: explicitArtist.isNotEmpty ? explicitArtist : cleanUploader,
    );
  }

  static ({String artist, String title})? _splitDashTitle(String raw) {
    for (final sep in const [' - ', ' — ', ' – ']) {
      final index = raw.indexOf(sep);
      if (index <= 0 || index + sep.length >= raw.length) continue;
      final left = raw.substring(0, index).trim();
      final right = raw.substring(index + sep.length).trim();
      if (left.isEmpty || right.isEmpty) continue;
      if (left.length > 60) continue;
      return (artist: left, title: right);
    }
    return null;
  }

  static String _cleanChannelName(String uploader) {
    final trimmed = uploader.trim();
    const topicSuffix = ' - Topic';
    if (trimmed.endsWith(topicSuffix) && trimmed.length > topicSuffix.length) {
      return trimmed.substring(0, trimmed.length - topicSuffix.length).trim();
    }
    return trimmed;
  }

  static String _normalizeResultUrl(
    String rawUrl,
    String id,
    ExternalSearchSource fallbackSource,
  ) {
    if (rawUrl.startsWith('http://') || rawUrl.startsWith('https://')) {
      return rawUrl;
    }
    if (fallbackSource == ExternalSearchSource.youtube && id.isNotEmpty) {
      return 'https://www.youtube.com/watch?v=$id';
    }
    return rawUrl;
  }

  static String? _pickThumbnail(Map<String, Object?> decoded) {
    final direct = decoded['thumbnail'];
    if (direct is String &&
        (direct.startsWith('https://') || direct.startsWith('http://'))) {
      return direct;
    }
    final list = decoded['thumbnails'];
    if (list is List) {
      for (var i = list.length - 1; i >= 0; i--) {
        final item = list[i];
        if (item is Map && item['url'] is String) {
          final url = (item['url'] as String).trim();
          if (url.startsWith('https://') || url.startsWith('http://')) {
            return url;
          }
        }
      }
    }
    return null;
  }

  /// Parses one stdout/stderr line from `yt-dlp --newline --progress`.
  @visibleForTesting
  static ExternalDownloadProgress? parseProgressLine(String line) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.startsWith('[ExtractAudio]') ||
        trimmed.startsWith('[Metadata]') ||
        trimmed.startsWith('[Fixup')) {
      return const ExternalDownloadProgress(
        phase: ExternalDownloadPhase.converting,
      );
    }
    final match = _progressPattern.firstMatch(trimmed);
    if (match != null) {
      final pct = double.tryParse(match.group(1)!);
      if (pct != null && pct.isFinite) {
        return ExternalDownloadProgress(
          phase: ExternalDownloadPhase.downloading,
          fraction: (pct / 100.0).clamp(0.0, 1.0).toDouble(),
        );
      }
    }
    return null;
  }

  static final _progressPattern = RegExp(r'^\[download\]\s+(\d+(?:\.\d+)?)%');

  static bool isDirectUrl(String query) {
    final trimmed = query.trim();
    final uri = Uri.tryParse(trimmed);
    return uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty;
  }

  @visibleForTesting
  static List<String> buildSearchArgs(
    String query, {
    required ExternalSearchSource source,
    int limit = 15,
    Uri? proxyUri,
  }) {
    final trimmed = query.trim();
    final direct = isDirectUrl(trimmed);
    final target = direct
        ? trimmed
        : switch (source) {
            ExternalSearchSource.youtube => 'ytsearch$limit:$trimmed',
            ExternalSearchSource.soundcloud => 'scsearch$limit:$trimmed',
          };
    return <String>[
      '--dump-json',
      if (direct) '--no-playlist' else '--flat-playlist',
      '--no-warnings',
      '--ignore-errors',
      '--socket-timeout',
      '15',
      if (proxyUri != null) ...['--proxy', proxyUri.toString()],
      target,
    ];
  }

  @visibleForTesting
  static List<String> buildDownloadArgs(
    ExternalTrackResult item, {
    required String outputTemplate,
    required bool savePermanent,
    String? ffmpegPath,
    Uri? proxyUri,
  }) => <String>[
    '--no-playlist',
    '--no-warnings',
    '--newline',
    '--progress',
    '--socket-timeout',
    '20',
    if (proxyUri != null) ...['--proxy', proxyUri.toString()],
    '-f',
    ffmpegPath == null
        ? 'bestaudio[ext=m4a]/bestaudio[ext=opus]/bestaudio[ext=webm]/bestaudio[ext=ogg]/bestaudio[ext=mp3]/bestaudio[ext=aac]'
        : 'bestaudio[ext=m4a]/bestaudio[acodec=opus]/bestaudio/best',
    if (ffmpegPath != null) ...[
      '--ffmpeg-location',
      ffmpegPath,
      '--extract-audio',
      '--audio-format',
      'best',
      '--audio-quality',
      '0',
      if (savePermanent) '--embed-metadata',
    ],
    '-o',
    outputTemplate,
    '--print',
    'after_move:filepath',
    item.webpageUrl,
  ];

  Future<Process> _startYtDlp(String binary, List<String> args) async {
    try {
      final process = await Process.start(binary, args);
      _activeProcesses.add(process);
      return process;
    } on ProcessException catch (error) {
      // ProcessException.toString() includes the query and proxy credentials.
      throw ExternalDiscoveryException(
        'yt-dlp: ${error.message} (${error.errorCode})',
      );
    }
  }

  @override
  Future<List<ExternalTrackResult>> search(
    String query, {
    required ExternalSearchSource source,
    int limit = 15,
    String? customBinaryPath,
    Uri? proxyUri,
    bool Function()? isCancelled,
  }) async {
    final trimmed = query.trim();
    if (_disposed || !isSupported || trimmed.isEmpty) return const [];
    final binary = await _resolveBinary(
      'yt-dlp',
      customPath: customBinaryPath,
      environment: _environment,
    );
    if (binary == null) {
      throw const ExternalDiscoveryException(
        'yt-dlp is not installed.',
        isMissingBinary: true,
      );
    }
    if (_disposed || (isCancelled?.call() ?? false)) return const [];

    final args = buildSearchArgs(
      trimmed,
      source: source,
      limit: limit,
      proxyUri: proxyUri,
    );

    final process = await _startYtDlp(binary, args);

    final stdoutBuffer = StringBuffer();
    final stderrBuffer = StringBuffer();
    final stdoutSub = process.stdout
        .transform(utf8.decoder)
        .listen(stdoutBuffer.write);
    final stderrSub = process.stderr
        .transform(utf8.decoder)
        .listen(stderrBuffer.write);

    Timer? cancelPoller;
    var canceled = false;
    if (isCancelled != null) {
      cancelPoller = Timer.periodic(const Duration(milliseconds: 100), (_) {
        if (_disposed || isCancelled()) {
          canceled = true;
          process.kill();
        }
      });
    }

    try {
      final exitCode = await process.exitCode;
      await Future.wait([stdoutSub.cancel(), stderrSub.cancel()]);
      if (_disposed || canceled || (isCancelled?.call() ?? false)) {
        return const [];
      }
      final parsed = parseSearchOutput(stdoutBuffer.toString(), source);
      if (parsed.isEmpty && exitCode != 0) {
        final errText = NetworkProxyPrefs.redactCredentials(
          stderrBuffer.toString().trim(),
          proxyUri: proxyUri,
        );
        throw ExternalDiscoveryException(
          errText.isNotEmpty ? errText : 'yt-dlp search failed ($exitCode).',
        );
      }
      return parsed;
    } finally {
      cancelPoller?.cancel();
      _activeProcesses.remove(process);
    }
  }

  @override
  Future<String> downloadToDirectory(
    ExternalTrackResult item, {
    required Directory targetDirectory,
    required bool savePermanent,
    String? customBinaryPath,
    Uri? proxyUri,
    void Function(ExternalDownloadProgress progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    if (_disposed || !isSupported) {
      throw const ExternalDiscoveryException('External download unavailable.');
    }
    final binary = await _resolveBinary(
      'yt-dlp',
      customPath: customBinaryPath,
      environment: _environment,
    );
    if (binary == null) {
      throw const ExternalDiscoveryException(
        'yt-dlp is not installed.',
        isMissingBinary: true,
      );
    }
    if (!await targetDirectory.exists()) {
      await targetDirectory.create(recursive: true);
    }
    if (_disposed || (isCancelled?.call() ?? false)) {
      throw const ExternalDiscoveryException('Download cancelled.');
    }

    onProgress?.call(
      const ExternalDownloadProgress(phase: ExternalDownloadPhase.resolving),
    );

    final ffmpegPath = await _resolveBinary(
      'ffmpeg',
      environment: _environment,
    );

    // Keep retries isolated: cancelling an extractor must never remove other
    // downloads or user files that happen to have the same title prefix.
    final stage = await targetDirectory.absolute.createTemp('.sone-download-');
    try {
      if (_disposed || (isCancelled?.call() ?? false)) {
        throw const ExternalDiscoveryException('Download cancelled.');
      }
      final outputTemplate =
          '${stage.path.replaceAll('%', '%%')}${Platform.pathSeparator}audio.%(ext)s';

      final args = buildDownloadArgs(
        item,
        outputTemplate: outputTemplate,
        savePermanent: savePermanent,
        ffmpegPath: ffmpegPath,
        proxyUri: proxyUri,
      );

      final process = await _startYtDlp(binary, args);

      String? finalPath;
      final stderrLines = <String>[];

      void handleLine(String line, {required bool isErr}) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) return;
        final progress = parseProgressLine(trimmed);
        if (progress != null) {
          onProgress?.call(progress);
          return;
        }
        if (!isErr && !trimmed.startsWith('[')) {
          finalPath = trimmed;
        } else if (isErr) {
          stderrLines.add(trimmed);
        }
      }

      final stdoutDone = process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .forEach((line) => handleLine(line, isErr: false));
      final stderrDone = process.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .forEach((line) => handleLine(line, isErr: true));

      Timer? cancelPoller;
      var canceled = false;
      if (isCancelled != null) {
        cancelPoller = Timer.periodic(const Duration(milliseconds: 100), (_) {
          if (_disposed || isCancelled()) {
            canceled = true;
            process.kill();
          }
        });
      }

      try {
        final (exitCode, _, _) = await (
          process.exitCode,
          stdoutDone,
          stderrDone,
        ).wait;
        if (_disposed || canceled || (isCancelled?.call() ?? false)) {
          throw const ExternalDiscoveryException('Download cancelled.');
        }
        final resolved = finalPath;
        if (exitCode != 0 ||
            resolved == null ||
            resolved.isEmpty ||
            File(resolved).absolute.parent.path != stage.path ||
            !await File(resolved).exists()) {
          final rawErr = stderrLines.isNotEmpty
              ? stderrLines.last
              : 'yt-dlp failed with exit code $exitCode.';
          throw ExternalDiscoveryException(
            NetworkProxyPrefs.redactCredentials(rawErr, proxyUri: proxyUri),
          );
        }
        final dot = resolved.lastIndexOf('.');
        final extension = dot == -1
            ? ''
            : resolved.substring(dot).toLowerCase();
        return await publishDownload(
          File(resolved),
          item,
          targetDirectory: targetDirectory,
          extension: extension == '.webm' ? '.weba' : extension,
          savePermanent: savePermanent,
          cancelled: () => _disposed || (isCancelled?.call() ?? false),
          ffmpegPath: ffmpegPath,
        );
      } finally {
        cancelPoller?.cancel();
        _activeProcesses.remove(process);
      }
    } finally {
      await stage.delete(recursive: true);
    }
  }

  /// Both extractors publish only a completed audio file. The metadata
  /// supplied to the catalog is independent of optional desktop tagging.
  static Future<String> publishDownload(
    File file,
    ExternalTrackResult item, {
    required Directory targetDirectory,
    required String extension,
    required bool savePermanent,
    required bool Function() cancelled,
    String? ffmpegPath,
  }) async {
    if (!isSupportedAudioPath('audio$extension')) {
      throw const ExternalDiscoveryException('Unsupported audio container.');
    }
    if (savePermanent && !Platform.isAndroid && !cancelled()) {
      final binary = ffmpegPath ?? await _resolveBinary('ffmpeg');
      if (binary != null) {
        await _applyCleanTags(binary, file.path, item, extension: extension);
      }
    }
    final name = _sanitizeFilename(
      !savePermanent
          ? item.id
          : item.artist.isEmpty
          ? item.title
          : '${item.artist} - ${item.title}',
    );
    final base = '${targetDirectory.path}${Platform.pathSeparator}$name';
    var path = '$base$extension';
    for (
      var n = 2;
      await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.notFound;
      n++
    ) {
      if (cancelled()) {
        throw const ExternalDiscoveryException('Download cancelled.');
      }
      path = '$base ($n)$extension';
    }
    if (cancelled()) {
      throw const ExternalDiscoveryException('Download cancelled.');
    }
    return (await file.rename(path)).path;
  }

  @visibleForTesting
  static List<String> buildTagRewriteArgs(
    String sourcePath,
    String targetPath, {
    required String title,
    required String artist,
  }) => <String>[
    '-v',
    'error',
    '-y',
    '-i',
    sourcePath,
    '-map',
    '0',
    '-map_metadata',
    '0',
    '-map_metadata:s:a',
    '0:s:a',
    '-c',
    'copy',
    if (title.isNotEmpty) ...[
      '-metadata',
      'title=$title',
      '-metadata:s:a',
      'title=$title',
    ],
    if (artist.isNotEmpty) ...[
      '-metadata',
      'artist=$artist',
      '-metadata:s:a',
      'artist=$artist',
    ],
    if (targetPath.toLowerCase().endsWith('.weba')) ...['-f', 'webm'],
    targetPath,
  ];

  static Future<void> _applyCleanTags(
    String ffmpegPath,
    String filePath,
    ExternalTrackResult item, {
    required String extension,
  }) async {
    final cleanTitle = item.title.trim();
    final cleanArtist = item.artist.trim();
    if (cleanTitle.isEmpty && cleanArtist.isEmpty) return;

    final dot = filePath.lastIndexOf('.');
    final stem = dot > 0 ? filePath.substring(0, dot) : filePath;
    final tempPath = '$stem.sone_tag$extension';
    final tempFile = File(tempPath);

    try {
      final result = await Process.run(
        ffmpegPath,
        buildTagRewriteArgs(
          filePath,
          tempPath,
          title: cleanTitle,
          artist: cleanArtist,
        ),
      );
      if (result.exitCode == 0 &&
          await tempFile.exists() &&
          await tempFile.length() > 0) {
        await tempFile.rename(filePath);
      }
    } catch (_) {
      // Keep the downloaded file intact if ffmpeg tag rewriting fails.
    } finally {
      try {
        if (await tempFile.exists()) {
          await tempFile.delete();
        }
      } on FileSystemException {
        // Ignore temp cleanup failures.
      }
    }
  }

  static String _sanitizeFilename(String raw) {
    final cleaned = raw
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (cleaned.isEmpty) return 'track';
    return cleaned.length > 96 ? cleaned.substring(0, 96).trim() : cleaned;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final process in _activeProcesses.toList(growable: false)) {
      process.kill();
    }
    _activeProcesses.clear();
  }
}
