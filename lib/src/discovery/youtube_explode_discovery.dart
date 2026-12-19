import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart' as yt;

import '../network_proxy.dart';
import 'yt_dlp_discovery.dart';

/// Android YouTube discovery/download adapter backed by pure Dart
/// `youtube_explode_dart`. Desktop builds keep using the external `yt-dlp`
/// binary through [YtDlpDiscoveryClient].
final class YoutubeExplodeDiscoveryClient implements ExternalDiscoveryClient {
  YoutubeExplodeDiscoveryClient({
    bool? isSupportedOverride,
    this.timeout = const Duration(seconds: 25),
  }) : _isSupportedOverride = isSupportedOverride;

  final bool? _isSupportedOverride;
  final Duration timeout;
  final Set<yt.YoutubeExplode> _activeClients = {};
  bool _disposed = false;

  // VisionOS streams still work without a PO token/JS solver. The default
  // androidSdkless/ios clients in youtube_explode_dart 3.1.0 currently return
  // 403 for media URLs.
  static const _visionOsClient = yt.YoutubeApiClient({
    'context': {
      'client': {
        'clientName': 'VISIONOS',
        'clientVersion': '1.02',
        'deviceMake': 'Apple',
        'deviceModel': 'RealityDevice17,1',
        'userAgent':
            'Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15',
        'osName': 'visionOS',
        'osVersion': '26.5.23O471',
        'hl': 'en',
        'timeZone': 'UTC',
        'utcOffsetMinutes': 0,
      },
    },
  }, 'https://www.youtube.com/youtubei/v1/player?prettyPrint=false');

  @override
  bool get isSupported => _isSupportedOverride ?? Platform.isAndroid;

  @override
  Set<ExternalSearchSource> get supportedSources => const {
    ExternalSearchSource.youtube,
  };

  @override
  Future<bool> checkAvailable({String? customBinaryPath}) async =>
      !_disposed && isSupported;

  yt.YoutubeExplode _openClient() {
    final client = yt.YoutubeExplode();
    _activeClients.add(client);
    return client;
  }

  void _closeClient(yt.YoutubeExplode client) {
    _activeClients.remove(client);
    try {
      client.close();
    } catch (_) {
      // Closing an already-failed HTTP client is harmless.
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
    if (_disposed || !isSupported) return const [];
    if (source != ExternalSearchSource.youtube) {
      throw const ExternalDiscoveryException(
        'SoundCloud is not available on Android.',
      );
    }
    final trimmed = query.trim();
    if (trimmed.isEmpty) return const [];
    if (isCancelled?.call() ?? false) return const [];

    final client = _openClient();
    try {
      if (YtDlpDiscoveryClient.isDirectUrl(trimmed)) {
        if (yt.VideoId.parseVideoId(trimmed) == null) {
          throw const ExternalDiscoveryException('Enter a valid YouTube link.');
        }
        final video = await client.videos.get(trimmed).timeout(timeout);
        if (_disposed || (isCancelled?.call() ?? false)) return const [];
        return [mapVideo(video)];
      }

      final videos = await client.search.search(trimmed).timeout(timeout);
      if (_disposed || (isCancelled?.call() ?? false)) return const [];
      final results = <ExternalTrackResult>[];
      for (final video in videos) {
        if (results.length >= limit) break;
        results.add(mapVideo(video));
      }
      return List.unmodifiable(results);
    } on ExternalDiscoveryException {
      rethrow;
    } catch (error) {
      throw ExternalDiscoveryException(
        _describeError(error, proxyUri: proxyUri),
      );
    } finally {
      _closeClient(client);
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
      throw const ExternalDiscoveryException('YouTube download unavailable.');
    }
    if (item.source != ExternalSearchSource.youtube) {
      throw const ExternalDiscoveryException(
        'SoundCloud is not available on Android.',
      );
    }
    bool cancelled() => _disposed || (isCancelled?.call() ?? false);

    final client = _openClient();
    File? tempFile;
    File? finalFile;
    try {
      onProgress?.call(
        const ExternalDownloadProgress(phase: ExternalDownloadPhase.resolving),
      );
      final videoId =
          yt.VideoId.parseVideoId(item.webpageUrl) ??
          yt.VideoId.parseVideoId(item.id);
      if (videoId == null) {
        throw const ExternalDiscoveryException('Invalid YouTube link.');
      }
      final manifest = await client.videos.streamsClient
          .getManifest(videoId, ytClients: const [_visionOsClient])
          .timeout(timeout);
      if (cancelled()) {
        throw const ExternalDiscoveryException('Download cancelled.');
      }
      final stream = selectAudioStream(manifest);
      final extension = extensionForStream(stream);
      await targetDirectory.create(recursive: true);
      final baseName = savePermanent
          ? await _uniqueBaseName(
              targetDirectory,
              _sanitizeFilename(
                item.artist.isNotEmpty
                    ? '${item.artist} - ${item.title}'
                    : item.title,
              ),
              extension,
            )
          : _sanitizeFilename(videoId);
      final path = _join(targetDirectory.path, '$baseName$extension');
      final target = finalFile = File(path);
      final temp = tempFile = File('$path.sone-part');
      if (await temp.exists()) await temp.delete();

      final totalBytes = stream.size.totalBytes;
      var receivedBytes = 0;
      onProgress?.call(
        ExternalDownloadProgress(
          phase: ExternalDownloadPhase.downloading,
          fraction: totalBytes > 0 ? 0 : null,
        ),
      );
      final sink = temp.openWrite(mode: FileMode.writeOnly);
      try {
        await for (final chunk in client.videos.streamsClient.get(stream)) {
          if (cancelled()) {
            throw const ExternalDiscoveryException('Download cancelled.');
          }
          sink.add(chunk);
          receivedBytes += chunk.length;
          onProgress?.call(
            ExternalDownloadProgress(
              phase: ExternalDownloadPhase.downloading,
              fraction: totalBytes > 0
                  ? (receivedBytes / totalBytes).clamp(0.0, 1.0)
                  : null,
            ),
          );
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (cancelled()) {
        throw const ExternalDiscoveryException('Download cancelled.');
      }
      if (await target.exists()) await target.delete();
      await temp.rename(target.path);
      tempFile = null;
      finalFile = null;
      return target.path;
    } on ExternalDiscoveryException {
      rethrow;
    } catch (error) {
      throw ExternalDiscoveryException(
        _describeError(error, proxyUri: proxyUri),
      );
    } finally {
      _closeClient(client);
      if (tempFile != null) {
        try {
          if (await tempFile.exists()) await tempFile.delete();
        } on FileSystemException {
          // Ignore partial cleanup failures.
        }
      }
      if (finalFile != null) {
        try {
          if (await finalFile.exists()) await finalFile.delete();
        } on FileSystemException {
          // Ignore incomplete target cleanup failures.
        }
      }
    }
  }

  /// Maps a YouTube video search result into the shared discovery model.
  @visibleForTesting
  static ExternalTrackResult mapVideo(yt.Video video) {
    final parsed = YtDlpDiscoveryClient.resolveTrackAndArtist(
      rawTitle: video.title.trim(),
      explicitTrack: '',
      explicitArtist: '',
      uploader: video.author,
    );
    final title = parsed.title.trim().isEmpty
        ? video.title.trim()
        : parsed.title.trim();
    return ExternalTrackResult(
      id: 'youtube:${video.id.value}',
      title: title,
      artist: parsed.artist.trim(),
      duration: video.duration ?? Duration.zero,
      webpageUrl: video.url,
      source: ExternalSearchSource.youtube,
      thumbnailUrl: video.thumbnails.highResUrl,
    );
  }

  /// Prefers non-throttled audio-only streams, then MP4/m4a for reliable
  /// Android playback/metadata, then the highest bitrate candidate.
  @visibleForTesting
  static yt.AudioStreamInfo selectAudioStream(yt.StreamManifest manifest) {
    final audioOnly = manifest.audioOnly;
    if (audioOnly.isNotEmpty) {
      final defaultTracks = audioOnly
          .where(
            (stream) =>
                stream.audioTrack == null || stream.audioTrack!.audioIsDefault,
          )
          .toList(growable: false);
      final pool = defaultTracks.isNotEmpty
          ? defaultTracks
          : audioOnly.toList(growable: false);
      final mp4 = pool
          .where((stream) => stream.container == yt.StreamContainer.mp4)
          .toList(growable: false);
      return _highestBitrate(mp4.isNotEmpty ? mp4 : pool);
    }
    if (manifest.audio.isNotEmpty) {
      return _highestBitrate(manifest.audio.toList(growable: false));
    }
    throw const ExternalDiscoveryException(
      'This YouTube video has no playable audio stream.',
    );
  }

  static yt.AudioStreamInfo _highestBitrate(List<yt.AudioStreamInfo> streams) {
    streams.sort(
      (a, b) => b.bitrate.bitsPerSecond.compareTo(a.bitrate.bitsPerSecond),
    );
    return streams.first;
  }

  @visibleForTesting
  static String extensionForStream(yt.AudioStreamInfo stream) {
    return switch (stream.container) {
      yt.StreamContainer.mp4 => '.m4a',
      yt.StreamContainer.webM => '.opus',
      yt.StreamContainer.tgpp => '.aac',
      _ => '.${stream.container.name}',
    };
  }

  static String _sanitizeFilename(String raw) {
    final cleaned = raw
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (cleaned.isEmpty) return 'track';
    return cleaned.length > 96 ? cleaned.substring(0, 96).trim() : cleaned;
  }

  static Future<String> _uniqueBaseName(
    Directory dir,
    String base,
    String extension,
  ) async {
    Future<bool> exists(String name) async =>
        await FileSystemEntity.type(
          _join(dir.path, '$name$extension'),
          followLinks: false,
        ) !=
        FileSystemEntityType.notFound;
    if (!await exists(base)) return base;
    for (var i = 2; i < 100; i++) {
      final candidate = '$base ($i)';
      if (!await exists(candidate)) return candidate;
    }
    return '${base}_${DateTime.now().millisecondsSinceEpoch}';
  }

  static String _join(String dir, String name) =>
      '$dir${Platform.pathSeparator}$name';

  String _describeError(Object error, {Uri? proxyUri}) {
    final message = switch (error) {
      TimeoutException() => 'YouTube request timed out.',
      SocketException() => 'Network error while contacting YouTube.',
      yt.RequestLimitExceededException() =>
        'YouTube rate limit exceeded. Try again later.',
      yt.VideoRequiresPurchaseException() =>
        'This YouTube video requires a purchase.',
      yt.VideoUnplayableException(:final message) =>
        message.split('\n').first.trim(),
      yt.YoutubeExplodeException(:final message) =>
        message.split('\n').first.trim(),
      _ => 'YouTube request failed.',
    };
    return NetworkProxyPrefs.redactCredentials(
      message.isEmpty ? 'YouTube request failed.' : message,
      proxyUri: proxyUri,
    );
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final client in _activeClients.toList(growable: false)) {
      _closeClient(client);
    }
    _activeClients.clear();
  }
}
