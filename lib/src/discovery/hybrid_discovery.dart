import 'dart:io';

import 'yt_dlp_discovery.dart';

/// Desktop: YouTube is built in; SoundCloud and a single YouTube fallback
/// use the optional external tool. A missing tool never disables YouTube.
final class HybridDiscoveryClient implements ExternalDiscoveryClient {
  HybridDiscoveryClient({required this.youtube, required this.ytDlp});

  final ExternalDiscoveryClient youtube;
  final ExternalDiscoveryClient ytDlp;
  bool _disposed = false;

  @override
  bool get isSupported => youtube.isSupported || ytDlp.isSupported;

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
    if (_disposed) return false;
    if (source == ExternalSearchSource.youtube && youtube.isSupported) {
      return youtube.checkAvailable(source: source);
    }
    return ytDlp.checkAvailable(
      source: source,
      customBinaryPath: customBinaryPath,
    );
  }

  Future<T> _run<T>(
    ExternalSearchSource source,
    bool Function() cancelled,
    Future<T> Function(ExternalDiscoveryClient) invoke,
  ) async {
    if (source == ExternalSearchSource.soundcloud || !youtube.isSupported) {
      return invoke(ytDlp);
    }
    try {
      return await invoke(youtube);
    } on ExternalDiscoveryException catch (original) {
      if (!original.canFallback || cancelled() || !ytDlp.isSupported) rethrow;
      try {
        return await invoke(ytDlp);
      } on ExternalDiscoveryException catch (fallback) {
        // Binary lookup happens inside the operation, so it cannot go stale
        // between a separate presence check and starting the fallback.
        if (fallback.isMissingBinary) throw original;
        rethrow;
      }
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
    bool cancelled() => _disposed || (isCancelled?.call() ?? false);
    if (cancelled() || query.trim().isEmpty) return const [];
    return _run(
      source,
      cancelled,
      (client) => client.search(
        query,
        source: source,
        limit: limit,
        customBinaryPath: customBinaryPath,
        proxyUri: proxyUri,
        isCancelled: cancelled,
      ),
    );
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
    bool cancelled() => _disposed || (isCancelled?.call() ?? false);
    if (cancelled()) {
      throw const ExternalDiscoveryException('Download cancelled.');
    }
    return _run(
      item.source,
      cancelled,
      (client) => client.downloadToDirectory(
        item,
        targetDirectory: targetDirectory,
        savePermanent: savePermanent,
        customBinaryPath: customBinaryPath,
        proxyUri: proxyUri,
        onProgress: onProgress,
        isCancelled: cancelled,
      ),
    );
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    youtube.dispose();
    ytDlp.dispose();
  }
}
