import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart' as yt;

import '../network_proxy.dart';
import 'yt_dlp_discovery.dart';

/// Built-in YouTube adapter for Android and desktop.
final class YoutubeExplodeDiscoveryClient implements ExternalDiscoveryClient {
  YoutubeExplodeDiscoveryClient({this.timeout = const Duration(seconds: 25)});

  static int _nextDownload = 0;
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
  bool get isSupported =>
      Platform.isAndroid ||
      Platform.isLinux ||
      Platform.isMacOS ||
      Platform.isWindows;

  @override
  Set<ExternalSearchSource> get supportedSources => const {
    ExternalSearchSource.youtube,
  };

  @override
  Future<bool> checkAvailable({
    required ExternalSearchSource source,
    String? customBinaryPath,
  }) async => !_disposed && isSupported && supportedSources.contains(source);

  yt.YoutubeExplode _openClient(Uri? proxyUri) {
    final client = withDiscoveryProxy(proxyUri, () => yt.YoutubeExplode());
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
        'SoundCloud is not supported by the YouTube client.',
      );
    }
    final trimmed = query.trim();
    if (trimmed.isEmpty) return const [];
    if (isCancelled?.call() ?? false) return const [];

    final client = _openClient(proxyUri);
    try {
      if (YtDlpDiscoveryClient.isDirectUrl(trimmed)) {
        if (ExternalSearchSource.fromUrl(trimmed) !=
                ExternalSearchSource.youtube ||
            yt.VideoId.parseVideoId(trimmed) == null) {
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
      if (_disposed || (isCancelled?.call() ?? false)) return const [];
      throw _failure(error, proxyUri);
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
        'SoundCloud is not supported by the YouTube client.',
      );
    }
    bool cancelled() => _disposed || (isCancelled?.call() ?? false);

    if (cancelled()) {
      throw const ExternalDiscoveryException('Download cancelled.');
    }
    final client = _openClient(proxyUri);
    File? tempFile;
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
      // Separate partials even if the user cancels and immediately retries.
      final temp = tempFile = File(
        _join(
          targetDirectory.path,
          '$videoId-$pid-${_nextDownload++}.sone-part',
        ),
      );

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
        await for (final chunk
            in client.videos.streamsClient.get(stream).timeout(timeout)) {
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
      if (receivedBytes == 0 ||
          (totalBytes > 0 && receivedBytes != totalBytes)) {
        throw const ExternalDiscoveryException(
          'Incomplete YouTube audio stream.',
          canFallback: true,
        );
      }
      final path = await YtDlpDiscoveryClient.publishDownload(
        temp,
        item,
        targetDirectory: targetDirectory,
        extension: extension,
        savePermanent: savePermanent,
        cancelled: cancelled,
      );
      tempFile = null;
      return path;
    } on ExternalDiscoveryException {
      rethrow;
    } catch (error) {
      if (cancelled()) {
        throw const ExternalDiscoveryException('Download cancelled.');
      }
      throw _failure(error, proxyUri);
    } finally {
      _closeClient(client);
      if (tempFile != null) {
        try {
          if (await tempFile.exists()) await tempFile.delete();
        } on FileSystemException {
          // Ignore partial cleanup failures.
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

  /// Never save muxed video as audio. Prefer the default language, then
  /// M4A, then the best bitrate within that group.
  @visibleForTesting
  static yt.AudioOnlyStreamInfo selectAudioStream(yt.StreamManifest manifest) {
    yt.AudioOnlyStreamInfo? best;
    var bestRank = -1;
    for (final stream in manifest.audioOnly) {
      final mp4 = stream.container == yt.StreamContainer.mp4;
      if (!mp4 && stream.container != yt.StreamContainer.webM) continue;
      final rank =
          ((stream.audioTrack?.audioIsDefault ?? true) ? 2 : 0) + (mp4 ? 1 : 0);
      if (rank > bestRank ||
          (rank == bestRank &&
              stream.bitrate.bitsPerSecond > best!.bitrate.bitsPerSecond)) {
        best = stream;
        bestRank = rank;
      }
    }
    return best ??
        (throw const ExternalDiscoveryException(
          'This YouTube video has no supported audio-only stream.',
          canFallback: true,
        ));
  }

  static String extensionForStream(yt.AudioOnlyStreamInfo stream) =>
      stream.container == yt.StreamContainer.mp4 ? '.m4a' : '.weba';

  static String _join(String dir, String name) =>
      '$dir${Platform.pathSeparator}$name';

  ExternalDiscoveryException _failure(Object error, Uri? proxyUri) =>
      ExternalDiscoveryException(
        _describeError(error, proxyUri: proxyUri),
        canFallback:
            error is! FileSystemException &&
            error is! yt.VideoRequiresPurchaseException &&
            error is! yt.VideoUnavailableException &&
            error is! yt.RequestLimitExceededException,
      );

  String _describeError(Object error, {Uri? proxyUri}) {
    final message = switch (error) {
      TimeoutException() => 'YouTube request timed out.',
      FileSystemException() => 'Could not save YouTube audio.',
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
