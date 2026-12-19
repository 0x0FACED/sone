import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../library.dart';
import '../local/local_library.dart';
import '../network_proxy.dart';
import 'yt_dlp_discovery.dart';

/// Availability of the external desktop discovery tool (`yt-dlp`).
enum ExternalToolStatus { checking, available, missing, unsupported }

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

/// Application controller for desktop `yt-dlp` search, temporary preview
/// playback, and permanent library import.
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
    if (!_client.isSupported) {
      _toolStatus = ExternalToolStatus.unsupported;
    } else {
      unawaited(_sweepStalePreviewFiles());
      unawaited(_sweepStalePartialDownloads());
      unawaited(checkAvailability());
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

  ExternalToolStatus _toolStatus = ExternalToolStatus.checking;
  ExternalSearchSource _source = ExternalSearchSource.youtube;
  String _query = '';
  bool _searching = false;
  String? _searchError;
  List<ExternalTrackResult> _results = const [];

  final _itemStates = <String, ExternalItemTaskState>{};
  final _previewPaths = <String, String>{};
  final _previewOrder = <String>[];
  final _downloadCancelled = <String, bool>{};

  int _searchGen = 0;
  int _previewGen = 0;
  String? _activePreviewId;
  bool _disposed = false;

  bool get isSupported => _client.isSupported;
  Set<ExternalSearchSource> get supportedSources => _client.supportedSources;
  ExternalToolStatus get toolStatus => _toolStatus;
  ExternalSearchSource get source => _source;
  String get query => _query;
  bool get isSearching => _searching;
  String? get searchError => _searchError;
  List<ExternalTrackResult> get results => _results;
  NetworkProxyPrefs get proxyPrefs =>
      _proxyPrefs?.value ?? const NetworkProxyPrefs();

  void _onProxyChanged() {
    if (_disposed) return;
    notifyListeners();
  }

  ExternalItemTaskState stateFor(String id) =>
      _itemStates[id] ?? const ExternalItemTaskState();

  Future<void> checkAvailability() async {
    if (_disposed) return;
    if (!_client.isSupported) {
      _toolStatus = ExternalToolStatus.unsupported;
      notifyListeners();
      return;
    }
    _toolStatus = ExternalToolStatus.checking;
    notifyListeners();
    final available = await _client.checkAvailable();
    if (_disposed) return;
    _toolStatus = available
        ? ExternalToolStatus.available
        : ExternalToolStatus.missing;
    notifyListeners();
  }

  void setSource(ExternalSearchSource next) {
    if (_disposed || next == _source || !supportedSources.contains(next)) {
      return;
    }
    _source = next;
    notifyListeners();
    if (_query.trim().isNotEmpty) {
      unawaited(search(_query));
    }
  }

  void clearSearch() {
    _searchGen++;
    _query = '';
    _searching = false;
    _searchError = null;
    _results = const [];
    notifyListeners();
  }

  Future<void> search(String rawQuery) async {
    if (_disposed || !_client.isSupported) return;
    final trimmed = rawQuery.trim();
    _query = rawQuery;
    final gen = ++_searchGen;

    if (trimmed.isEmpty) {
      _searching = false;
      _searchError = null;
      _results = const [];
      notifyListeners();
      return;
    }

    _searching = true;
    _searchError = null;
    notifyListeners();

    try {
      final found = await _client.search(
        trimmed,
        source: _source,
        proxyUri: _proxyPrefs?.value.activeUri,
        isCancelled: () => _disposed || gen != _searchGen,
      );
      if (_disposed || gen != _searchGen) return;
      _toolStatus = ExternalToolStatus.available;
      _results = found;
      _searching = false;
      notifyListeners();
    } on ExternalDiscoveryException catch (failure) {
      if (_disposed || gen != _searchGen) return;
      _searching = false;
      if (failure.isMissingBinary) {
        _toolStatus = ExternalToolStatus.missing;
      } else {
        _searchError = failure.message;
      }
      notifyListeners();
    } catch (_) {
      if (_disposed || gen != _searchGen) return;
      _searching = false;
      _searchError = 'Search failed.';
      notifyListeners();
    }
  }

  Future<void> playResult(ExternalTrackResult item) async {
    if (_disposed || !_client.isSupported) return;

    final existing = _itemStates[item.id];
    final permanentPath = existing?.downloadedPath;
    if (permanentPath != null && await File(permanentPath).exists()) {
      _playLocal(item, permanentPath, permanent: true);
      return;
    }

    final cachedPreview = _previewPaths[item.id];
    if (cachedPreview != null && await File(cachedPreview).exists()) {
      _touchPreviewOrder(item.id);
      _playLocal(item, cachedPreview, permanent: false);
      return;
    }

    final prevPreview = _activePreviewId;
    if (prevPreview != null &&
        prevPreview != item.id &&
        _itemStates[prevPreview]?.status ==
            ExternalItemTaskStatus.preparingPreview) {
      _itemStates.remove(prevPreview);
    }

    final gen = ++_previewGen;
    _activePreviewId = item.id;
    _itemStates[item.id] = const ExternalItemTaskState(
      status: ExternalItemTaskStatus.preparingPreview,
      phase: ExternalDownloadPhase.resolving,
    );
    notifyListeners();

    try {
      final dir = _resolvePreviewDir();
      final path = await _client.downloadToDirectory(
        item,
        targetDirectory: dir,
        savePermanent: false,
        proxyUri: _proxyPrefs?.value.activeUri,
        onProgress: (progress) {
          if (_disposed || gen != _previewGen) return;
          if (_itemStates[item.id]?.status !=
              ExternalItemTaskStatus.preparingPreview) {
            return;
          }
          _itemStates[item.id] = ExternalItemTaskState(
            status: ExternalItemTaskStatus.preparingPreview,
            progress: progress.fraction,
            phase: progress.phase,
          );
          notifyListeners();
        },
        isCancelled: () => _disposed || gen != _previewGen,
      );
      if (_disposed || gen != _previewGen) return;

      _previewPaths[item.id] = path;
      _touchPreviewOrder(item.id);
      await _pruneOldPreviews();
      if (_disposed || gen != _previewGen) return;

      if (_itemStates[item.id]?.status ==
          ExternalItemTaskStatus.preparingPreview) {
        _itemStates.remove(item.id);
      }
      _activePreviewId = null;
      notifyListeners();
      _playLocal(item, path, permanent: false);
    } on ExternalDiscoveryException catch (failure) {
      if (_disposed || gen != _previewGen) return;
      _activePreviewId = null;
      if (failure.isMissingBinary) {
        _toolStatus = ExternalToolStatus.missing;
        _itemStates.remove(item.id);
      } else {
        _itemStates[item.id] = ExternalItemTaskState(
          status: ExternalItemTaskStatus.failed,
          error: failure.message,
        );
      }
      notifyListeners();
    } catch (_) {
      if (_disposed || gen != _previewGen) return;
      _activePreviewId = null;
      _itemStates[item.id] = const ExternalItemTaskState(
        status: ExternalItemTaskStatus.failed,
        error: 'Preview failed.',
      );
      notifyListeners();
    }
  }

  Future<void> downloadResult(ExternalTrackResult item) async {
    if (_disposed || !_client.isSupported) return;
    final current = _itemStates[item.id];
    if (current?.status == ExternalItemTaskStatus.downloading) return;
    if (current?.status == ExternalItemTaskStatus.downloaded &&
        current?.downloadedPath != null &&
        await File(current!.downloadedPath!).exists()) {
      return;
    }

    _downloadCancelled[item.id] = false;
    _itemStates[item.id] = const ExternalItemTaskState(
      status: ExternalItemTaskStatus.downloading,
      phase: ExternalDownloadPhase.resolving,
    );
    notifyListeners();

    try {
      final dir = await _resolveDownloadsDir();
      final path = await _client.downloadToDirectory(
        item,
        targetDirectory: dir,
        savePermanent: true,
        proxyUri: _proxyPrefs?.value.activeUri,
        onProgress: (progress) {
          if (_disposed || (_downloadCancelled[item.id] ?? false)) return;
          _itemStates[item.id] = ExternalItemTaskState(
            status: ExternalItemTaskStatus.downloading,
            progress: progress.fraction,
            phase: progress.phase,
          );
          notifyListeners();
        },
        isCancelled: () => _disposed || (_downloadCancelled[item.id] ?? false),
      );
      if (_disposed || (_downloadCancelled[item.id] ?? false)) return;

      final local = _localLibrary;
      String indexedPath = path;
      if (local != null) {
        final imported = await local.importExternalTrack(
          path,
          folderPath: dir.path,
          folderLabel: 'Sone Downloads',
          fallbackTitle: item.title,
          fallbackArtist: item.artist,
          fallbackDuration: item.duration,
        );
        if (imported?.localPath != null) {
          indexedPath = imported!.localPath!;
        }
      }
      if (_disposed) return;

      _downloadCancelled.remove(item.id);
      _itemStates[item.id] = ExternalItemTaskState(
        status: ExternalItemTaskStatus.downloaded,
        downloadedPath: indexedPath,
      );
      notifyListeners();
    } on ExternalDiscoveryException catch (failure) {
      if (_disposed) return;
      final wasCancelled = _downloadCancelled.remove(item.id) ?? false;
      if (wasCancelled) {
        _itemStates.remove(item.id);
      } else if (failure.isMissingBinary) {
        _toolStatus = ExternalToolStatus.missing;
        _itemStates.remove(item.id);
      } else {
        _itemStates[item.id] = ExternalItemTaskState(
          status: ExternalItemTaskStatus.failed,
          error: failure.message,
        );
      }
      notifyListeners();
    } catch (_) {
      if (_disposed) return;
      _downloadCancelled.remove(item.id);
      _itemStates[item.id] = const ExternalItemTaskState(
        status: ExternalItemTaskStatus.failed,
        error: 'Download failed.',
      );
      notifyListeners();
    }
  }

  void cancelItem(String id) {
    final current = _itemStates[id];
    if (current == null) return;
    if (current.status == ExternalItemTaskStatus.preparingPreview &&
        _activePreviewId == id) {
      _previewGen++;
      _activePreviewId = null;
      _itemStates.remove(id);
      notifyListeners();
    } else if (current.status == ExternalItemTaskStatus.downloading) {
      _downloadCancelled[id] = true;
      _itemStates.remove(id);
      notifyListeners();
    }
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
    for (final id in _downloadCancelled.keys.toList(growable: false)) {
      _downloadCancelled[id] = true;
    }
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
