import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../library.dart';
import '../local/local_library.dart';
import '../network_proxy.dart';
import 'yt_dlp_discovery.dart';

/// Availability of the selected discovery source.
enum ExternalToolStatus {
  checking,
  available,
  missing,
  unavailable,
  unsupported,
}

/// Per-item download or preview state in [ExternalSearchController].
enum ExternalItemTaskStatus {
  idle,
  preparingPreview,
  downloading,
  downloaded,
  failed,
}

@immutable
final class ExternalItemTaskState {
  const ExternalItemTaskState({
    this.status = ExternalItemTaskStatus.idle,
    this.progress,
    this.phase,
    this.downloadedPath,
    this.error,
  });

  final ExternalItemTaskStatus status;
  final double? progress;
  final ExternalDownloadPhase? phase;
  final String? downloadedPath;
  final String? error;
}

/// Application controller for online search, temporary preview playback, and
/// permanent library import.
final class ExternalSearchController extends ChangeNotifier {
  ExternalSearchController({
    required ExternalDiscoveryClient client,
    LocalLibraryController? localLibrary,
    required void Function(Track track) onPlayTrack,
    String? Function()? currentPlayingPath,
    ValueListenable<NetworkProxyPrefs>? proxyPrefs,
    Directory? previewDirectory,
    Directory? downloadsDirectory,
  }) : _client = client,
       _localLibrary = localLibrary,
       _onPlayTrack = onPlayTrack,
       _currentPlayingPath = currentPlayingPath,
       _proxyPrefs = proxyPrefs,
       _previewDirectory = previewDirectory,
       _downloadsDirectory = downloadsDirectory {
    final supported = _client.supportedSources;
    if (supported.isNotEmpty && !supported.contains(_source)) {
      _source = supported.first;
    }
    _proxyPrefs?.addListener(_onProxyChanged);
    if (isSupported) {
      unawaited(_sweepStalePreviewFiles());
      unawaited(_sweepStalePartialDownloads());
      unawaited(_checkSource(_source));
    }
  }

  static const _maxPreviewFiles = 6;

  final ExternalDiscoveryClient _client;
  final LocalLibraryController? _localLibrary;
  final void Function(Track track) _onPlayTrack;
  final String? Function()? _currentPlayingPath;
  final ValueListenable<NetworkProxyPrefs>? _proxyPrefs;
  final Directory? _previewDirectory;
  final Directory? _downloadsDirectory;

  final _availability = <ExternalSearchSource, ExternalToolStatus>{};
  final _availabilityChecks = <ExternalSearchSource, Future<void>>{};
  ExternalSearchSource _source = ExternalSearchSource.youtube;
  String _query = '';
  bool _searching = false;
  bool _hasSearched = false;
  String? _searchError;
  List<ExternalTrackResult> _results = const [];

  final _itemStates = <String, ExternalItemTaskState>{};
  final _previewPaths = <String, String>{};
  final _previewOrder = <String>[];
  final _downloadAttempts = <String, Object>{};

  int _searchGen = 0;
  int _previewGen = 0;
  String? _activePreviewId;
  ExternalItemTaskState? _previewTask;
  bool _disposed = false;

  bool get isSupported => _client.isSupported && supportedSources.isNotEmpty;
  Set<ExternalSearchSource> get supportedSources => _client.supportedSources;
  ExternalToolStatus get toolStatus => isSupported
      ? _availability[_source] ?? ExternalToolStatus.checking
      : ExternalToolStatus.unsupported;
  ExternalSearchSource get source => _source;
  String get query => _query;
  bool get isSearching => _searching;
  bool get hasSearched => _hasSearched;
  String? get searchError => _searchError;
  List<ExternalTrackResult> get results => _results;
  NetworkProxyPrefs get proxyPrefs =>
      _proxyPrefs?.value ?? const NetworkProxyPrefs();

  void _onProxyChanged() {
    if (_disposed) return;
    notifyListeners();
  }

  ExternalItemTaskState stateFor(String id) =>
      _itemStates[id] ?? previewStateFor(id) ?? const ExternalItemTaskState();

  ExternalItemTaskState? previewStateFor(String id) =>
      _activePreviewId == id ? _previewTask : null;

  Future<void> checkAvailability({String? query}) async {
    if (_disposed || !isSupported) return;
    final source = _source;
    final gen = _searchGen;
    final retry =
        toolStatus == ExternalToolStatus.missing ||
        toolStatus == ExternalToolStatus.unavailable;
    await _checkSource(source, recheck: true);
    if (!_disposed &&
        gen == _searchGen &&
        retry &&
        toolStatus == ExternalToolStatus.available) {
      await _search(query ?? _query, selectedSource: source);
    }
  }

  Future<void> _checkSource(
    ExternalSearchSource source, {
    bool recheck = false,
  }) {
    final previous = _availabilityChecks[source];
    if (previous != null &&
        (!recheck || _availability[source] == ExternalToolStatus.checking)) {
      return previous;
    }
    late final Future<void> check;
    void finish(ExternalToolStatus status) {
      if (_disposed || !identical(_availabilityChecks[source], check)) return;
      _availability[source] = status;
      if (_source == source) notifyListeners();
    }

    check = Future<bool>.sync(() => _client.checkAvailable(source: source))
        .then<void>(
          (available) => finish(
            available
                ? ExternalToolStatus.available
                : source == ExternalSearchSource.soundcloud
                ? ExternalToolStatus.missing
                : ExternalToolStatus.unavailable,
          ),
          onError: (Object _, StackTrace _) =>
              finish(ExternalToolStatus.unavailable),
        );
    _availabilityChecks[source] = check;
    _availability[source] = ExternalToolStatus.checking;
    if (_source == source) notifyListeners();
    return check;
  }

  bool _markToolMissing(ExternalSearchSource source, Future<void>? lastCheck) {
    if (source != ExternalSearchSource.soundcloud ||
        !identical(_availabilityChecks[source], lastCheck)) {
      return false;
    }
    _availabilityChecks.remove(source);
    _availability[source] = ExternalToolStatus.missing;
    if (_source == source) {
      _searchGen++;
      _searching = false;
      _searchError = null;
      _results = const [];
    }
    return true;
  }

  void setSource(ExternalSearchSource next, {String? query}) {
    if (_disposed || next == _source || !supportedSources.contains(next)) {
      return;
    }
    unawaited(_search(query ?? _query, selectedSource: next));
  }

  void clearSearch() {
    if (_disposed) return;
    _searchGen++;
    _query = '';
    _searching = false;
    _hasSearched = false;
    _searchError = null;
    _results = const [];
    notifyListeners();
  }

  Future<void> search(String rawQuery) => _search(rawQuery);

  Future<void> _search(
    String rawQuery, {
    ExternalSearchSource? selectedSource,
  }) async {
    if (_disposed || !isSupported) return;
    final trimmed = rawQuery.trim();
    final linkSource = ExternalSearchSource.fromUrl(trimmed);
    final source =
        selectedSource ??
        (linkSource != null && supportedSources.contains(linkSource)
            ? linkSource
            : _source);
    _query = rawQuery;
    final gen = ++_searchGen;
    bool cancelled() => _disposed || gen != _searchGen;

    if (_source != source) {
      _source = source;
      _results = const [];
      _hasSearched = false;
    }
    _searchError = null;

    // Keep an entered link intact when changing tabs, but don't search for it
    // on the wrong source. Submitting the link explicitly selects its tab.
    if (trimmed.isEmpty ||
        (linkSource != null &&
            linkSource != source &&
            supportedSources.contains(linkSource))) {
      _searching = false;
      _hasSearched = false;
      _results = const [];
      if (!_availability.containsKey(source)) {
        unawaited(_checkSource(source));
      } else {
        notifyListeners();
      }
      return;
    }

    _searching =
        toolStatus == ExternalToolStatus.checking ||
        toolStatus == ExternalToolStatus.available;
    notifyListeners();
    if (!_searching || cancelled()) return;
    if (toolStatus == ExternalToolStatus.checking) {
      await _checkSource(source);
      if (cancelled()) return;
    }
    if (toolStatus != ExternalToolStatus.available) {
      _searching = false;
      notifyListeners();
      return;
    }

    _hasSearched = true;
    final lastCheck = _availabilityChecks[source];
    try {
      final found = await _client.search(
        trimmed,
        source: source,
        proxyUri: _proxyPrefs?.value.activeUri,
        isCancelled: cancelled,
      );
      if (cancelled()) return;
      _results = found;
    } on ExternalDiscoveryException catch (failure) {
      if (cancelled()) return;
      _results = const [];
      if (failure.isMissingBinary && _markToolMissing(source, lastCheck)) {
        notifyListeners();
        return;
      }
      _searchError = failure.message;
    } catch (_) {
      if (cancelled()) return;
      _results = const [];
      _searchError = 'Search failed.';
    }
    _searching = false;
    notifyListeners();
  }

  Future<void> playResult(ExternalTrackResult item) async {
    if (_disposed || !isSupported) return;
    final id = item.id;
    final lastCheck = _availabilityChecks[item.source];
    final gen = ++_previewGen;
    bool cancelled() => _disposed || gen != _previewGen;

    void play(String path, {required bool permanent}) {
      _activePreviewId = null;
      _previewTask = null;
      notifyListeners();
      if (!cancelled()) _playLocal(item, path, permanent: permanent);
    }

    void fail(String error, {bool missing = false}) {
      _activePreviewId = null;
      _previewTask = null;
      if (!(missing && _markToolMissing(item.source, lastCheck)) &&
          !_downloadAttempts.containsKey(id) &&
          _itemStates[id]?.downloadedPath == null) {
        _itemStates[id] = ExternalItemTaskState(
          status: ExternalItemTaskStatus.failed,
          error: error,
        );
      }
      notifyListeners();
    }

    _activePreviewId = id;
    _previewTask = const ExternalItemTaskState(
      status: ExternalItemTaskStatus.preparingPreview,
      phase: ExternalDownloadPhase.resolving,
    );
    if (_itemStates[id]?.status == ExternalItemTaskStatus.failed) {
      _itemStates.remove(id);
    }
    notifyListeners();
    if (cancelled()) return;

    try {
      final existing = _itemStates[id];
      final permanentPath = existing?.downloadedPath;
      if (permanentPath != null) {
        final exists = await File(permanentPath).exists();
        if (cancelled()) return;
        if (exists) {
          play(permanentPath, permanent: true);
          return;
        }
        if (identical(_itemStates[id], existing)) _itemStates.remove(id);
      }

      final cachedPreview = _previewPaths[id];
      if (cachedPreview != null) {
        final exists = await File(cachedPreview).exists();
        if (cancelled()) return;
        if (exists) {
          _touchPreviewOrder(id);
          play(cachedPreview, permanent: false);
          return;
        }
      }

      final path = await _client.downloadToDirectory(
        item,
        targetDirectory: _resolvePreviewDir(),
        savePermanent: false,
        proxyUri: _proxyPrefs?.value.activeUri,
        onProgress: (progress) {
          if (cancelled()) return;
          _previewTask = ExternalItemTaskState(
            status: ExternalItemTaskStatus.preparingPreview,
            progress: progress.fraction,
            phase: progress.phase,
          );
          notifyListeners();
        },
        isCancelled: cancelled,
      );
      if (cancelled()) return;

      _previewPaths[id] = path;
      _touchPreviewOrder(id);
      await _pruneOldPreviews();
      if (cancelled()) return;
      play(path, permanent: false);
    } on ExternalDiscoveryException catch (failure) {
      if (cancelled()) return;
      fail(failure.message, missing: failure.isMissingBinary);
    } catch (_) {
      if (cancelled()) return;
      fail('Preview failed.');
    }
  }

  Future<void> downloadResult(ExternalTrackResult item) async {
    if (_disposed || !isSupported) return;
    final id = item.id;
    if (_downloadAttempts.containsKey(id)) return;
    final lastCheck = _availabilityChecks[item.source];
    final attempt = Object();
    _downloadAttempts[id] = attempt;
    bool cancelled() => _disposed || !identical(_downloadAttempts[id], attempt);

    try {
      final existingPath = _itemStates[id]?.downloadedPath;
      if (existingPath != null) {
        final exists = await File(existingPath).exists();
        if (cancelled() || exists) return;
      }

      _itemStates[id] = const ExternalItemTaskState(
        status: ExternalItemTaskStatus.downloading,
        phase: ExternalDownloadPhase.resolving,
      );
      notifyListeners();
      if (cancelled()) return;

      final dir = await _resolveDownloadsDir();
      if (cancelled()) return;
      final path = await _client.downloadToDirectory(
        item,
        targetDirectory: dir,
        savePermanent: true,
        proxyUri: _proxyPrefs?.value.activeUri,
        onProgress: (progress) {
          if (cancelled()) return;
          _itemStates[id] = ExternalItemTaskState(
            status: ExternalItemTaskStatus.downloading,
            progress: progress.fraction,
            phase: progress.phase,
          );
          notifyListeners();
        },
        isCancelled: cancelled,
      );
      if (cancelled()) return;

      final local = _localLibrary;
      var indexedPath = path;
      if (local != null) {
        final imported = await local.importExternalTrack(
          path,
          folderPath: dir.path,
          folderLabel: 'Sone Downloads',
          fallbackTitle: item.title,
          fallbackArtist: item.artist,
          fallbackDuration: item.duration,
        );
        if (cancelled()) return;
        indexedPath = imported?.localPath ?? path;
      }

      _itemStates[id] = ExternalItemTaskState(
        status: ExternalItemTaskStatus.downloaded,
        downloadedPath: indexedPath,
      );
    } on ExternalDiscoveryException catch (failure) {
      if (cancelled()) return;
      if (failure.isMissingBinary && _markToolMissing(item.source, lastCheck)) {
        _itemStates.remove(id);
      } else {
        _itemStates[id] = ExternalItemTaskState(
          status: ExternalItemTaskStatus.failed,
          error: failure.message,
        );
      }
    } catch (_) {
      if (cancelled()) return;
      _itemStates[id] = const ExternalItemTaskState(
        status: ExternalItemTaskStatus.failed,
        error: 'Download failed.',
      );
    } finally {
      if (!cancelled()) {
        _downloadAttempts.remove(id);
        notifyListeners();
      }
    }
  }

  void cancelItem(String id) {
    if (_disposed) return;
    if (_downloadAttempts.remove(id) != null) {
      if (_itemStates[id]?.status == ExternalItemTaskStatus.downloading) {
        _itemStates.remove(id);
      }
      notifyListeners();
    } else {
      cancelPreview(id);
    }
  }

  void cancelPreview(String id) {
    if (_disposed || _activePreviewId != id) return;
    _previewGen++;
    _activePreviewId = null;
    _previewTask = null;
    notifyListeners();
  }

  void _playLocal(
    ExternalTrackResult item,
    String path, {
    required bool permanent,
  }) {
    final sourceLabel = item.source == ExternalSearchSource.soundcloud
        ? 'SoundCloud'
        : 'YouTube';
    final track = Track(
      chatId: 0,
      messageId: path.hashCode & 0x7fffffff,
      title: item.title,
      artist: item.artist,
      duration: item.duration,
      localPath: path,
      sourceKey: permanent ? null : 'discovery:$sourceLabel',
    );
    _onPlayTrack(track);
  }

  Directory _resolvePreviewDir() =>
      _previewDirectory ??
      Directory(
        '${Directory.systemTemp.path}${Platform.pathSeparator}sone_yt_preview',
      );

  Future<Directory> _resolveDownloadsDir() async {
    final configured = _downloadsDirectory;
    if (configured != null) return configured;
    if (Platform.isAndroid) {
      final support = await getApplicationSupportDirectory();
      return Directory(
        '${support.path}${Platform.pathSeparator}Sone Downloads',
      );
    }
    final resolved = LocalLibraryController.defaultDownloadsDirectoryPath();
    if (resolved != null) return Directory(resolved);
    return Directory(
      '${Directory.systemTemp.path}${Platform.pathSeparator}Sone Downloads',
    );
  }

  void _touchPreviewOrder(String id) {
    _previewOrder.remove(id);
    _previewOrder.add(id);
  }

  Future<void> _pruneOldPreviews() async {
    final activePath = _currentPlayingPath?.call();
    while (_previewOrder.length > _maxPreviewFiles) {
      final oldestId = _previewOrder.first;
      final path = _previewPaths[oldestId];
      if (path != null && path == activePath) {
        if (_previewOrder.length <= _maxPreviewFiles + 1) break;
        _previewOrder.removeAt(0);
        _previewOrder.add(oldestId);
        continue;
      }
      _previewOrder.removeAt(0);
      _previewPaths.remove(oldestId);
      if (path != null) {
        try {
          final file = File(path);
          if (await file.exists()) await file.delete();
        } on FileSystemException {
          // Ignore locked temp file.
        }
      }
    }
  }

  Future<void> _sweepStalePreviewFiles() async {
    final dir = _resolvePreviewDir();
    try {
      if (!await dir.exists()) return;
      final activePath = _currentPlayingPath?.call();
      await for (final entity in dir.list(followLinks: false)) {
        if (_disposed) return;
        if (entity is! File) continue;
        if (_previewPaths.containsValue(entity.path) ||
            entity.path == activePath) {
          continue;
        }
        try {
          await entity.delete();
        } on FileSystemException {
          // Ignore temp file cleanup failures.
        }
      }
    } on FileSystemException {
      // Ignore temp directory scan errors.
    }
  }

  Future<void> _sweepStalePartialDownloads() async {
    final Directory dir;
    try {
      dir = await _resolveDownloadsDir();
    } catch (_) {
      return;
    }
    try {
      if (!await dir.exists()) return;
      await for (final entity in dir.list(followLinks: false)) {
        if (_disposed) return;
        if (entity is! File || !entity.path.endsWith('.sone-part')) {
          continue;
        }
        try {
          await entity.delete();
        } on FileSystemException {
          // Ignore partial cleanup failures.
        }
      }
    } on FileSystemException {
      // Ignore download directory scan errors.
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _proxyPrefs?.removeListener(_onProxyChanged);
    _searchGen++;
    _previewGen++;
    _downloadAttempts.clear();
    _availabilityChecks.clear();
    _client.dispose();
    for (final path in _previewPaths.values) {
      try {
        final file = File(path);
        if (file.existsSync()) file.deleteSync();
      } on FileSystemException {
        // Ignore cleanup failures at shutdown.
      }
    }
    _previewPaths.clear();
    _previewOrder.clear();
    super.dispose();
  }
}
