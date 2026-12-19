import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../local/audio_metadata.dart';
import '../local/local_library.dart';
import '../local/remote_artwork.dart';
import 'design.dart';

/// Experimental placement modes for the blurred now-playing artwork backdrop.
enum AmbientBackdropMode {
  off,
  fullScreen,
  topGlow,
  topAndMiniPlayer;

  static AmbientBackdropMode parse(String raw) => switch (raw) {
    'fullScreen' => AmbientBackdropMode.fullScreen,
    'topGlow' => AmbientBackdropMode.topGlow,
    'topAndMiniPlayer' => AmbientBackdropMode.topAndMiniPlayer,
    _ => AmbientBackdropMode.off,
  };

  AmbientArtworkPrefs toPrefs() => switch (this) {
    AmbientBackdropMode.off => const AmbientArtworkPrefs(enabled: false),
    AmbientBackdropMode.fullScreen ||
    AmbientBackdropMode.topAndMiniPlayer => const AmbientArtworkPrefs(),
    AmbientBackdropMode.topGlow => const AmbientArtworkPrefs(
      inMiniPlayer: false,
    ),
  };
}

/// Visual layout target for a [SoneAmbientBackdrop] texture.
enum AmbientBackdropPlacement {
  mainScreen,
  miniPlayer,
  playerCentered,
  fullScreen,
}

/// Exposes the active ambient artwork preferences to descendant shell surfaces.
final class AmbientBackdropScope extends InheritedWidget {
  const AmbientBackdropScope({
    required this.prefs,
    this.fullScreenMain = false,
    required super.child,
    super.key,
  });

  final AmbientArtworkPrefs prefs;
  final bool fullScreenMain;

  static AmbientBackdropScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AmbientBackdropScope>();

  static AmbientArtworkPrefs prefsOf(BuildContext context) =>
      maybeOf(context)?.prefs ?? const AmbientArtworkPrefs(enabled: false);

  static AmbientBackdropMode of(BuildContext context) {
    final scope = maybeOf(context);
    if (scope == null || !scope.prefs.anyActive) {
      return AmbientBackdropMode.off;
    }
    if (scope.fullScreenMain) return AmbientBackdropMode.fullScreen;
    return scope.prefs.activeInMiniPlayer
        ? AmbientBackdropMode.topAndMiniPlayer
        : AmbientBackdropMode.topGlow;
  }

  @override
  bool updateShouldNotify(AmbientBackdropScope oldWidget) =>
      prefs != oldWidget.prefs || fullScreenMain != oldWidget.fullScreenMain;
}

/// Provides access to remote artwork resolution for descendant [TrackArtwork]
/// widgets without coupling UI components to storage/network APIs.
final class TrackArtworkScope extends InheritedNotifier<RemoteArtworkResolver> {
  const TrackArtworkScope({
    required super.notifier,
    required super.child,
    super.key,
  });

  static RemoteArtworkResolver? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<TrackArtworkScope>()?.notifier;
}

final class _ArtworkRequest {
  _ArtworkRequest(this.path, this.completer);

  final String path;
  final Completer<Uint8List?> completer;
  int activeWatchers = 0;
}

final class _ArtworkCache {
  static const _maxEntries = 1000;
  static const _maxCacheBytes = 96 * 1024 * 1024;
  static const _maxNoEmbeddedPaths = 10000;
  static const _maxConcurrent = 4;
  static final _entries = <String, Uint8List>{};
  static final _noEmbeddedPaths = <String>{};
  static final _providers = <(String, int), ImageProvider>{};
  static final _precachedKeys = <(String, int)>{};
  static final _widthsByKey = <String, List<int>>{};
  static final _inFlight = <String, _ArtworkRequest>{};
  static final _queue = Queue<_ArtworkRequest>();
  static int _totalBytes = 0;
  static int _running = 0;
  static bool _imageCacheConfigured = false;

  static void ensureImageCacheCapacity() {
    if (_imageCacheConfigured) return;
    _imageCacheConfigured = true;
    final cache = PaintingBinding.instance.imageCache;
    if (cache.maximumSize < 1500) cache.maximumSize = 1500;
    if (cache.maximumSizeBytes < (128 << 20)) {
      cache.maximumSizeBytes = 128 << 20;
    }
  }

  static void store(String key, Uint8List? bytes) {
    if (bytes == null) {
      if (_noEmbeddedPaths.length >= _maxNoEmbeddedPaths) {
        _noEmbeddedPaths.remove(_noEmbeddedPaths.first);
      }
      _noEmbeddedPaths.add(key);
      return;
    }
    _noEmbeddedPaths.remove(key);
    final previous = _entries.remove(key);
    if (previous != null) {
      _totalBytes -= previous.lengthInBytes;
    }
    _entries[key] = bytes;
    _totalBytes += bytes.lengthInBytes;
    while (_entries.length > _maxEntries ||
        (_totalBytes > _maxCacheBytes && _entries.length > 1)) {
      final evicted = _entries.keys.first;
      final removed = _entries.remove(evicted);
      if (removed != null) {
        _totalBytes -= removed.lengthInBytes;
      }
      _providers.removeWhere((entry, _) => entry.$1 == evicted);
      _precachedKeys.removeWhere((entry) => entry.$1 == evicted);
      _widthsByKey.remove(evicted);
    }
  }

  static ImageProvider providerFor(String key, Uint8List bytes, int width) {
    ensureImageCacheCapacity();
    final cacheKey = (key, width);
    return _providers.putIfAbsent(cacheKey, () {
      (_widthsByKey[key] ??= <int>[]).add(width);
      return ResizeImage.resizeIfNeeded(width, null, MemoryImage(bytes));
    });
  }

  static ImageProvider? fallbackProviderFor(String key, int targetWidth) {
    final widths = _widthsByKey[key];
    if (widths == null || widths.isEmpty) return null;
    for (final width in widths) {
      if (width != targetWidth) {
        final provider = _providers[(key, width)];
        if (provider != null) return provider;
      }
    }
    return null;
  }

  static ({bool hit, Uint8List? bytes}) peek(String key) {
    final value = _entries.remove(key);
    if (value != null) {
      _entries[key] = value;
      return (hit: true, bytes: value);
    }
    if (_noEmbeddedPaths.contains(key)) {
      return (hit: true, bytes: null);
    }
    return (hit: false, bytes: null);
  }

  static void invalidate(String key) {
    final removed = _entries.remove(key);
    if (removed != null) {
      _totalBytes -= removed.lengthInBytes;
    }
    _noEmbeddedPaths.remove(key);
    _precachedKeys.removeWhere((entry) => entry.$1 == key);
    final widths = _widthsByKey.remove(key);
    if (widths != null) {
      final imageCache = PaintingBinding.instance.imageCache;
      for (final width in widths) {
        final provider = _providers.remove((key, width));
        if (provider != null) {
          imageCache.evict(provider);
        }
      }
    }
  }

  static _ArtworkRequest? acquire(String path, {bool priority = false}) {
    final existing = _inFlight[path];
    if (existing != null) {
      existing.activeWatchers++;
      if (priority && _queue.remove(existing)) {
        _queue.addFirst(existing);
      }
      return existing;
    }
    final request = _ArtworkRequest(path, Completer<Uint8List?>())
      ..activeWatchers = 1;
    _inFlight[path] = request;
    if (priority) {
      _queue.addFirst(request);
    } else {
      _queue.addLast(request);
    }
    _drain();
    return request;
  }

  static void release(_ArtworkRequest request) {
    if (request.activeWatchers > 0) request.activeWatchers--;
    if (request.activeWatchers == 0 && !request.completer.isCompleted) {
      // Cancel queued requests that scrolled off-screen before disk I/O starts.
      if (_queue.remove(request)) {
        _inFlight.remove(request.path);
        request.completer.complete(null);
      }
    }
  }

  static void _drain() {
    while (_running < _maxConcurrent && _queue.isNotEmpty) {
      final next = _queue.removeFirst();
      if (next.activeWatchers <= 0) {
        _inFlight.remove(next.path);
        if (!next.completer.isCompleted) next.completer.complete(null);
        continue;
      }
      _running++;
      unawaited(_run(next));
    }
  }

  static Future<void> _run(_ArtworkRequest request) async {
    Uint8List? bytes;
    try {
      bytes = await readAudioArtwork(request.path);
      store(request.path, bytes);
    } catch (_) {
      bytes = null;
    } finally {
      _inFlight.remove(request.path);
      if (!request.completer.isCompleted) {
        request.completer.complete(bytes);
      }
      _running--;
      _drain();
    }
  }
}

typedef ArtworkWarmupEntry = ({
  String? localPath,
  String title,
  String artist,
  String album,
});

/// Evicts cached artwork bytes and decoded image entries for [key].
void invalidateTrackArtwork(String key) {
  _ArtworkCache.invalidate(key);
  _ArtworkAccentCache.invalidate(key);
}

/// Normalizes any candidate cover color into a readable dark-UI accent color.
Color normalizeArtworkAccent(Color raw) {
  final hsl = HSLColor.fromColor(raw);
  if (hsl.saturation < 0.14) {
    return hsl.withSaturation(0.08).withLightness(0.76).toColor();
  }
  return hsl
      .withSaturation(hsl.saturation.clamp(0.32, 0.62))
      .withLightness(hsl.lightness.clamp(0.68, 0.78))
      .toColor();
}

/// Extracts and normalizes a dominant accent color from encoded image [bytes].
Future<Color?> extractArtworkAccent(Uint8List bytes) async {
  ui.Codec? codec;
  ui.Image? image;
  try {
    codec = await ui.instantiateImageCodec(
      bytes,
      targetWidth: 32,
      targetHeight: 32,
    );
    final frame = await codec.getNextFrame();
    image = frame.image;
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (data == null) return null;
    return _pickAccentFromRgba(data.buffer.asUint8List());
  } on Object {
    return null;
  } finally {
    image?.dispose();
    codec?.dispose();
  }
}

Color? _pickAccentFromRgba(Uint8List rgba) {
  const buckets = 24;
  final weights = List<double>.filled(buckets, 0);
  final sumR = List<double>.filled(buckets, 0);
  final sumG = List<double>.filled(buckets, 0);
  final sumB = List<double>.filled(buckets, 0);
  var allR = 0.0;
  var allG = 0.0;
  var allB = 0.0;
  var allCount = 0;

  for (var i = 0; i + 3 < rgba.length; i += 4) {
    final a = rgba[i + 3];
    if (a < 128) continue;
    final r = rgba[i];
    final g = rgba[i + 1];
    final b = rgba[i + 2];
    allR += r;
    allG += g;
    allB += b;
    allCount++;

    final maxC = math.max(r, math.max(g, b));
    final minC = math.min(r, math.min(g, b));
    final delta = maxC - minC;
    if (maxC == 0 || delta == 0) continue;
    final sat = delta / maxC;
    final val = maxC / 255.0;
    if (sat < 0.18 || val < 0.16 || val > 0.96) continue;

    final rf = r / 255.0;
    final gf = g / 255.0;
    final bf = b / 255.0;
    final df = delta / 255.0;
    double hue;
    if (maxC == r) {
      hue = 60.0 * (((gf - bf) / df) % 6);
    } else if (maxC == g) {
      hue = 60.0 * (((bf - rf) / df) + 2);
    } else {
      hue = 60.0 * (((rf - gf) / df) + 4);
    }
    if (hue < 0) hue += 360.0;
    final bucket = ((hue / 360.0) * buckets).floor().clamp(0, buckets - 1);
    final weight = sat * (0.4 + 0.6 * (1.0 - (val - 0.58).abs()));
    weights[bucket] += weight;
    sumR[bucket] += r * weight;
    sumG[bucket] += g * weight;
    sumB[bucket] += b * weight;
  }

  if (allCount == 0) return null;
  var bestBucket = -1;
  var bestWeight = 0.0;
  for (var i = 0; i < buckets; i++) {
    if (weights[i] > bestWeight) {
      bestWeight = weights[i];
      bestBucket = i;
    }
  }
  final Color candidate;
  if (bestBucket >= 0 && bestWeight > 0) {
    candidate = Color.fromARGB(
      255,
      (sumR[bestBucket] / bestWeight).round().clamp(0, 255),
      (sumG[bestBucket] / bestWeight).round().clamp(0, 255),
      (sumB[bestBucket] / bestWeight).round().clamp(0, 255),
    );
  } else {
    candidate = Color.fromARGB(
      255,
      (allR / allCount).round().clamp(0, 255),
      (allG / allCount).round().clamp(0, 255),
      (allB / allCount).round().clamp(0, 255),
    );
  }
  return normalizeArtworkAccent(candidate);
}

final class _ArtworkAccentCache {
  static const _maxEntries = 128;
  static final _entries = <String, Color?>{};

  static ({bool hit, Color? color}) peek(String key) {
    if (!_entries.containsKey(key)) return (hit: false, color: null);
    final value = _entries.remove(key);
    _entries[key] = value;
    return (hit: true, color: value);
  }

  static void store(String key, Color? color) {
    _entries.remove(key);
    _entries[key] = color;
    while (_entries.length > _maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }

  static void invalidate(String key) => _entries.remove(key);
}

/// Pre-populates in-memory bytes and decoded row thumbnails from disk caches
/// (never issuing network calls) so scrolling displays cached covers on frame 0.
Future<void> prewarmTrackArtworkList(
  BuildContext context, {
  required List<ArtworkWarmupEntry> tracks,
  required double size,
  required bool Function() shouldContinue,
}) async {
  if (tracks.isEmpty || !shouldContinue() || !context.mounted) return;
  _ArtworkCache.ensureImageCacheCapacity();
  final resolver = TrackArtworkScope.maybeOf(context);
  final dpr = MediaQuery.devicePixelRatioOf(context);
  final cacheWidth = math.max(1, (size * dpr).round());
  var nextIndex = 0;

  Future<void> worker() async {
    while (nextIndex < tracks.length) {
      if (!shouldContinue() || !context.mounted) return;
      final track = tracks[nextIndex++];
      final resolved = await _resolveWarmupBytes(track, resolver);
      if (!shouldContinue() || !context.mounted) return;
      if (resolved != null) {
        final pair = (resolved.key, cacheWidth);
        if (_ArtworkCache._precachedKeys.add(pair)) {
          if (_ArtworkCache._precachedKeys.length > 2000) {
            _ArtworkCache._precachedKeys.remove(
              _ArtworkCache._precachedKeys.first,
            );
          }
          final provider = _ArtworkCache.providerFor(
            resolved.key,
            resolved.bytes,
            cacheWidth,
          );
          await precacheImage(provider, context, onError: (_, _) {});
        }
      }
    }
  }

  await Future.wait([worker(), worker()]);
}

Future<({String key, Uint8List bytes})?> _resolveWarmupBytes(
  ArtworkWarmupEntry track,
  RemoteArtworkResolver? resolver,
) async {
  final path = track.localPath;
  if (path != null) {
    final cached = _ArtworkCache.peek(path);
    if (cached.hit) {
      if (cached.bytes != null) {
        return (key: path, bytes: cached.bytes!);
      }
    } else if (resolver?.hasCustomArtwork(path) ?? false) {
      final custom = await resolver!.readCustomArtwork(path);
      if (custom != null) {
        _ArtworkCache.store(path, custom);
        return (key: path, bytes: custom);
      }
    } else if (resolver?.isKnownNoEmbedded(path) ?? false) {
      _ArtworkCache.store(path, null);
    } else {
      final request = _ArtworkCache.acquire(path);
      if (request != null) {
        try {
          final bytes = await request.completer.future;
          resolver?.markEmbeddedResult(path, hasEmbedded: bytes != null);
          if (bytes != null) {
            return (key: path, bytes: bytes);
          }
        } finally {
          _ArtworkCache.release(request);
        }
      }
    }
  }

  final remoteKey = RemoteArtworkStore.buildCacheKey(
    title: track.title,
    artist: track.artist,
    album: track.album,
  );
  if (remoteKey == null) return null;
  final fullKey = 'remote:$remoteKey';
  final cached = _ArtworkCache.peek(fullKey);
  if (cached.hit) {
    return cached.bytes == null ? null : (key: fullKey, bytes: cached.bytes!);
  }
  if (resolver == null) return null;
  final remoteBytes = await resolver.readCachedRemoteArtwork(
    title: track.title,
    artist: track.artist,
    album: track.album,
  );
  if (remoteBytes == null) return null;
  _ArtworkCache.store(fullKey, remoteBytes);
  return (key: fullKey, bytes: remoteBytes);
}

/// Renders embedded local cover art when available, falling back to cached or
/// remote metadata artwork (when enabled), or Sone's cover artwork.
final class TrackArtwork extends StatefulWidget {
  const TrackArtwork({
    required this.artwork,
    this.localPath,
    this.title = '',
    this.artist = '',
    this.album = '',
    this.size,
    this.radius = SoneRadius.artwork,
    this.priority = false,
    this.precacheHiRes = false,
    this.crossfade = false,
    super.key,
  });

  final int? artwork;
  final String? localPath;
  final String title;
  final String artist;
  final String album;
  final double? size;
  final double radius;
  final bool priority;
  final bool precacheHiRes;

  /// Animates cover changes in the player, unless reduced motion is enabled.
  final bool crossfade;

  @override
  State<TrackArtwork> createState() => _TrackArtworkState();
}

final class _CancelToken {
  bool cancelled = false;
}

mixin _ArtworkResolutionMixin<T extends StatefulWidget> on State<T> {
  Uint8List? _bytes;
  String? _loadedKey;
  bool _resolving = false;
  bool _resolvingRemote = false;
  _ArtworkRequest? _request;
  _CancelToken? _remoteToken;
  RemoteArtworkResolver? _resolver;
  bool _lastRemoteEnabled = false;
  int _lastArtworkRevision = 0;
  int _artworkEpoch = 0;

  String? get _targetLocalPath;
  String get _targetTitle;
  String get _targetArtist;
  String get _targetAlbum;
  bool get _targetPriority;

  void _onArtworkResolved() {}

  void _syncDependencies() {
    final resolver = TrackArtworkScope.maybeOf(context);
    final enabled = resolver?.remoteArtworkEnabled ?? false;
    final artworkRevision = resolver?.artworkRevision ?? 0;
    final resolverChanged = !identical(_resolver, resolver);
    final artworkRevised = artworkRevision != _lastArtworkRevision;
    final reenabled = enabled && !_lastRemoteEnabled;
    _resolver = resolver;
    _lastRemoteEnabled = enabled;
    _lastArtworkRevision = artworkRevision;
    if (_artworkEpoch == 0 ||
        resolverChanged ||
        artworkRevised ||
        (reenabled && _bytes == null)) {
      _releaseRequest();
      _cancelRemote();
      _syncArtwork();
    }
  }

  void _resetArtworkResolution() {
    _releaseRequest();
    _cancelRemote();
    _syncArtwork();
  }

  void _disposeArtworkResolution() {
    _cancelRemote();
    _releaseRequest();
  }

  void _cancelRemote() {
    _remoteToken?.cancelled = true;
    _remoteToken = null;
  }

  void _releaseRequest() {
    final request = _request;
    if (request != null) {
      _request = null;
      _ArtworkCache.release(request);
    }
  }

  void _syncArtwork() {
    final epoch = ++_artworkEpoch;
    _bytes = null;
    _loadedKey = null;
    _resolving = false;
    _resolvingRemote = false;
    final path = _targetLocalPath;
    if (path != null) {
      final cached = _ArtworkCache.peek(path);
      if (cached.hit) {
        if (cached.bytes != null) {
          _bytes = cached.bytes;
          _loadedKey = path;
          return;
        }
        _tryRemoteFallback(epoch);
        return;
      }
      if (_resolver?.hasCustomArtwork(path) ?? false) {
        _resolving = true;
        unawaited(_awaitCustomArtwork(epoch, path, _resolver!));
        return;
      }
      if (_resolver?.isKnownNoEmbedded(path) ?? false) {
        _ArtworkCache.store(path, null);
        _tryRemoteFallback(epoch);
        return;
      }
      final request = _ArtworkCache.acquire(path, priority: _targetPriority);
      _request = request;
      if (request != null) {
        _resolving = true;
        unawaited(_awaitLocalRequest(epoch, path, request));
      }
      return;
    }

    _tryRemoteFallback(epoch);
  }

  Future<void> _awaitCustomArtwork(
    int epoch,
    String path,
    RemoteArtworkResolver resolver,
  ) async {
    final custom = await resolver.readCustomArtwork(path);
    if (!mounted || epoch != _artworkEpoch) return;
    if (custom != null) {
      _resolving = false;
      _ArtworkCache.store(path, custom);
      setState(() {
        _bytes = custom;
        _loadedKey = path;
      });
      _onArtworkResolved();
      return;
    }
    if (resolver.isKnownNoEmbedded(path)) {
      _ArtworkCache.store(path, null);
      _tryRemoteFallback(epoch, notify: true);
      return;
    }
    final request = _ArtworkCache.acquire(path, priority: _targetPriority);
    _request = request;
    if (request != null) {
      _resolving = true;
      unawaited(_awaitLocalRequest(epoch, path, request));
      return;
    }
    _resolving = false;
    _onArtworkResolved();
  }

  Future<void> _awaitLocalRequest(
    int epoch,
    String path,
    _ArtworkRequest request,
  ) async {
    final bytes = await request.completer.future;
    if (!mounted || epoch != _artworkEpoch) return;
    _resolver?.markEmbeddedResult(path, hasEmbedded: bytes != null);
    _request = null;
    _ArtworkCache.release(request);
    if (bytes != null) {
      _resolving = false;
      setState(() {
        _bytes = bytes;
        _loadedKey = path;
      });
      _onArtworkResolved();
      return;
    }
    _tryRemoteFallback(epoch, notify: true);
  }

  void _tryRemoteFallback(int epoch, {bool notify = false}) {
    final resolver = _resolver;
    final remoteKey = resolver == null
        ? null
        : RemoteArtworkStore.buildCacheKey(
            title: _targetTitle,
            artist: _targetArtist,
            album: _targetAlbum,
          );
    if (resolver == null || remoteKey == null) {
      _resolving = false;
      _resolvingRemote = false;
      if (notify) _onArtworkResolved();
      return;
    }
    final fullKey = 'remote:$remoteKey';
    final cached = _ArtworkCache.peek(fullKey);
    if (cached.hit && cached.bytes != null) {
      _resolving = false;
      _resolvingRemote = false;
      if (notify) {
        setState(() {
          _bytes = cached.bytes;
          _loadedKey = fullKey;
        });
        _onArtworkResolved();
      } else {
        _bytes = cached.bytes;
        _loadedKey = fullKey;
      }
      return;
    }
    _resolving = true;
    _resolvingRemote = true;
    final token = _CancelToken();
    _remoteToken = token;
    if (notify) _onArtworkResolved();
    unawaited(_awaitRemoteLookup(fullKey, resolver, epoch, token));
  }

  Future<void> _awaitRemoteLookup(
    String fullKey,
    RemoteArtworkResolver resolver,
    int epoch,
    _CancelToken token,
  ) async {
    final bytes = await resolver.resolveRemoteArtwork(
      title: _targetTitle,
      artist: _targetArtist,
      album: _targetAlbum,
      priority: _targetPriority,
      isCancelled: () => token.cancelled,
    );
    if (!mounted || token.cancelled || epoch != _artworkEpoch) return;
    _resolving = false;
    _resolvingRemote = false;
    if (bytes != null) {
      _ArtworkCache.store(fullKey, bytes);
      setState(() {
        _bytes = bytes;
        _loadedKey = fullKey;
      });
    }
    _onArtworkResolved();
  }
}

final class _TrackArtworkState extends State<TrackArtwork>
    with _ArtworkResolutionMixin<TrackArtwork> {
  static const _crossfadeDuration = Duration(milliseconds: 180);

  String? _precachedKey;

  @override
  String? get _targetLocalPath => widget.localPath;

  @override
  String get _targetTitle => widget.title;

  @override
  String get _targetArtist => widget.artist;

  @override
  String get _targetAlbum => widget.album;

  @override
  bool get _targetPriority => widget.priority;

  @override
  void _onArtworkResolved() => _scheduleHiResPrecache();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final previousRevision = _lastArtworkRevision;
    _syncDependencies();
    if (_lastArtworkRevision != previousRevision) {
      _precachedKey = null;
    }
    _scheduleHiResPrecache();
  }

  @override
  void didUpdateWidget(covariant TrackArtwork oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.localPath != widget.localPath ||
        oldWidget.title != widget.title ||
        oldWidget.artist != widget.artist ||
        oldWidget.album != widget.album) {
      _precachedKey = null;
      _resetArtworkResolution();
    }
    _scheduleHiResPrecache();
  }

  @override
  void dispose() {
    _disposeArtworkResolution();
    super.dispose();
  }

  void _scheduleHiResPrecache() {
    if (!widget.precacheHiRes) return;
    final bytes = _bytes;
    final key = _loadedKey;
    if (bytes == null || key == null || _precachedKey == key) return;
    _precachedKey = key;
    final provider = _ArtworkCache.providerFor(key, bytes, 512);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(precacheImage(provider, context));
    });
  }

  static Widget _expandingLayoutBuilder(
    Widget? currentChild,
    List<Widget> previousChildren,
  ) => Stack(
    fit: StackFit.expand,
    alignment: Alignment.center,
    children: [...previousChildren, ?currentChild],
  );

  @override
  Widget build(BuildContext context) {
    final animate =
        widget.crossfade && !MediaQuery.disableAnimationsOf(context);
    final placeholder = SizedBox.expand(
      key: animate ? ValueKey('placeholder:${widget.artwork}') : null,
      child: CustomPaint(painter: _CoverPainter(widget.artwork)),
    );
    final bytes = _bytes;
    final cacheKey = _loadedKey;
    final Widget visual;
    if (bytes != null && cacheKey != null) {
      final edge = widget.size;
      final dpr = MediaQuery.devicePixelRatioOf(context);
      final cacheWidth = edge == null ? 512 : math.max(1, (edge * dpr).round());
      final provider = _ArtworkCache.providerFor(cacheKey, bytes, cacheWidth);
      final fallback = _ArtworkCache.fallbackProviderFor(cacheKey, cacheWidth);
      visual = SizedBox.expand(
        key: animate ? ValueKey('image:$cacheKey:$cacheWidth') : null,
        child: Image(
          image: provider,
          width: double.infinity,
          height: double.infinity,
          fit: BoxFit.cover,
          gaplessPlayback: !widget.crossfade,
          filterQuality: FilterQuality.medium,
          frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
            if (wasSynchronouslyLoaded) return child;
            final underlay = fallback != null
                ? Image(
                    image: fallback,
                    width: double.infinity,
                    height: double.infinity,
                    fit: BoxFit.cover,
                    filterQuality: FilterQuality.medium,
                    frameBuilder: (_, innerChild, innerFrame, innerSync) =>
                        innerSync || innerFrame != null
                        ? innerChild
                        : placeholder,
                    errorBuilder: (context, error, stackTrace) => placeholder,
                  )
                : placeholder;
            if (!animate) {
              return frame != null ? child : underlay;
            }
            return Stack(
              fit: StackFit.expand,
              children: [
                underlay,
                AnimatedOpacity(
                  opacity: frame != null ? 1.0 : 0.0,
                  duration: _crossfadeDuration,
                  child: child,
                ),
              ],
            );
          },
          errorBuilder: (context, error, stackTrace) => placeholder,
        ),
      );
    } else {
      visual = placeholder;
    }

    final cover = IgnorePointer(
      child: ExcludeSemantics(
        child: ClipRRect(
          borderRadius: BorderRadius.circular(widget.radius),
          child: animate
              ? AnimatedSwitcher(
                  duration: _crossfadeDuration,
                  layoutBuilder: _expandingLayoutBuilder,
                  child: visual,
                )
              : visual,
        ),
      ),
    );
    final edge = widget.size;
    return edge == null
        ? AspectRatio(aspectRatio: 1, child: cover)
        : SizedBox.square(dimension: edge, child: cover);
  }
}

/// Renders a heavily blurred, low-resolution ambient layer from the active
/// track's artwork without blocking input or hurting scroll frame times.
final class SoneAmbientBackdrop extends StatefulWidget {
  const SoneAmbientBackdrop({
    required this.placement,
    required this.demo,
    this.enabled = true,
    this.artwork,
    this.localPath,
    this.title = '',
    this.artist = '',
    this.album = '',
    super.key,
  });

  final AmbientBackdropPlacement placement;
  final bool enabled;
  final bool demo;
  final int? artwork;
  final String? localPath;
  final String title;
  final String artist;
  final String album;

  @override
  State<SoneAmbientBackdrop> createState() => _SoneAmbientBackdropState();
}

/// Bounded LRU cache of pre-blurred, pre-scrimmed ambient textures so UI frames
/// render a single lightweight [RawImage] quad with zero runtime blur/mask cost.
final class _AmbientImageCache {
  static const _maxEntries = 16;
  static final _entries = <String, ui.Image>{};

  static ui.Image? peekClone(String key) {
    final existing = _entries.remove(key);
    if (existing == null) return null;
    _entries[key] = existing;
    return existing.clone();
  }

  static void store(String key, ui.Image image) {
    final previous = _entries.remove(key);
    previous?.dispose();
    _entries[key] = image;
    while (_entries.length > _maxEntries) {
      final oldestKey = _entries.keys.first;
      _entries.remove(oldestKey)?.dispose();
    }
  }

  static ui.Image bake({
    required AmbientBackdropPlacement placement,
    ui.Image? sourceImage,
    int? demoArtwork,
  }) {
    final (w, h) = switch (placement) {
      AmbientBackdropPlacement.miniPlayer => (160, 64),
      AmbientBackdropPlacement.playerCentered => (200, 200),
      AmbientBackdropPlacement.mainScreen ||
      AmbientBackdropPlacement.fullScreen => (160, 320),
    };
    final rect = Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble());
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder, rect);

    final sigma = switch (placement) {
      AmbientBackdropPlacement.miniPlayer => 18.0,
      AmbientBackdropPlacement.playerCentered => 16.0,
      AmbientBackdropPlacement.mainScreen ||
      AmbientBackdropPlacement.fullScreen => 15.0,
    };
    canvas.saveLayer(
      rect,
      Paint()
        ..imageFilter = ui.ImageFilter.blur(
          sigmaX: sigma,
          sigmaY: sigma,
          tileMode: TileMode.mirror,
        ),
    );
    if (sourceImage != null) {
      final srcSize = Size(
        sourceImage.width.toDouble(),
        sourceImage.height.toDouble(),
      );
      final fitted = applyBoxFit(BoxFit.cover, srcSize, rect.size);
      final srcRect = Alignment.center.inscribe(
        fitted.source,
        Offset.zero & srcSize,
      );
      final align = placement == AmbientBackdropPlacement.mainScreen
          ? const Alignment(0, 0.25)
          : Alignment.center;
      final dstRect = align.inscribe(fitted.destination, rect);
      canvas.drawImageRect(
        sourceImage,
        srcRect,
        dstRect,
        Paint()..filterQuality = FilterQuality.medium,
      );
    } else {
      final edge = math.max(w, h).toDouble();
      final dy = placement == AmbientBackdropPlacement.mainScreen
          ? h * 0.08
          : 0.0;
      canvas.save();
      canvas.translate((w - edge) / 2, (h - edge) / 2 + dy);
      _CoverPainter(demoArtwork).paint(canvas, Size.square(edge));
      canvas.restore();
    }
    canvas.restore();

    switch (placement) {
      case AmbientBackdropPlacement.miniPlayer:
        canvas.drawRect(
          rect,
          Paint()
            ..shader =
                ui.Gradient.linear(Offset.zero, Offset(w.toDouble(), 0), [
                  SonePalette.elevated.withValues(alpha: 0.60),
                  SonePalette.elevated.withValues(alpha: 0.78),
                ]),
        );
      case AmbientBackdropPlacement.fullScreen:
        canvas.drawRect(
          rect,
          Paint()
            ..shader = ui.Gradient.linear(
              Offset.zero,
              Offset(0, h.toDouble()),
              [
                SonePalette.background.withValues(alpha: 0.64),
                SonePalette.background.withValues(alpha: 0.78),
                SonePalette.background.withValues(alpha: 0.88),
              ],
              const [0.0, 0.48, 1.0],
            ),
        );
      case AmbientBackdropPlacement.mainScreen:
        canvas.drawRect(
          rect,
          Paint()..color = SonePalette.background.withValues(alpha: 0.44),
        );
        canvas.drawRect(
          rect,
          Paint()
            ..blendMode = ui.BlendMode.dstIn
            ..shader = ui.Gradient.linear(
              Offset.zero,
              Offset(0, h.toDouble()),
              const [
                Color(0x99FFFFFF),
                Color(0xFFFFFFFF),
                Color(0x99FFFFFF),
                Color(0x00FFFFFF),
              ],
              const [0.0, 0.16, 0.50, 0.84],
            ),
        );
      case AmbientBackdropPlacement.playerCentered:
        canvas.drawRect(
          rect,
          Paint()..color = SonePalette.background.withValues(alpha: 0.42),
        );
        canvas.drawRect(
          rect,
          Paint()
            ..blendMode = ui.BlendMode.dstIn
            ..shader = ui.Gradient.radial(
              Offset(w / 2, h / 2),
              w / 2,
              const [
                Color(0xFFFFFFFF),
                Color(0xCCFFFFFF),
                Color(0x52FFFFFF),
                Color(0x00FFFFFF),
              ],
              const [0.0, 0.46, 0.76, 1.0],
            ),
        );
    }

    final picture = recorder.endRecording();
    try {
      return picture.toImageSync(w, h);
    } finally {
      picture.dispose();
    }
  }
}

final class _SoneAmbientBackdropState extends State<SoneAmbientBackdrop>
    with
        SingleTickerProviderStateMixin,
        _ArtworkResolutionMixin<SoneAmbientBackdrop> {
  static const _crossfadeDuration = Duration(milliseconds: 360);

  late final AnimationController _progress;
  late final CurvedAnimation _incomingOpacity;
  late final Animation<double> _outgoingOpacity;

  @override
  void initState() {
    super.initState();
    _progress = AnimationController(vsync: this, duration: _crossfadeDuration)
      ..addStatusListener(_onStatusChanged);
    _incomingOpacity = CurvedAnimation(
      parent: _progress,
      curve: Curves.easeInOutCubic,
    );
    _outgoingOpacity = ReverseAnimation(_incomingOpacity);
  }

  bool _initialized = false;
  bool _baking = false;
  int _bakeEpoch = 0;
  String? _currentKey;
  ui.Image? _currentImage;
  String? _outgoingKey;
  ui.Image? _outgoingImage;

  @override
  String? get _targetLocalPath => widget.localPath;

  @override
  String get _targetTitle => widget.title;

  @override
  String get _targetArtist => widget.artist;

  @override
  String get _targetAlbum => widget.album;

  @override
  bool get _targetPriority => false;

  @override
  void _onArtworkResolved() {
    if (!mounted) return;
    setState(_syncTransition);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncDependencies();
    if (!_initialized) {
      _initialized = true;
      final target = _resolveTargetSync();
      if (!target.pending) {
        _currentKey = target.key;
        _currentImage = target.image;
        _progress.value = target.key == null ? 0.0 : 1.0;
      }
    } else {
      _syncTransition();
    }
  }

  @override
  void didUpdateWidget(covariant SoneAmbientBackdrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    final trackChanged =
        oldWidget.localPath != widget.localPath ||
        oldWidget.title != widget.title ||
        oldWidget.artist != widget.artist ||
        oldWidget.album != widget.album;
    if (trackChanged) {
      _resetArtworkResolution();
    }
    if (trackChanged ||
        oldWidget.placement != widget.placement ||
        oldWidget.enabled != widget.enabled ||
        oldWidget.demo != widget.demo ||
        oldWidget.artwork != widget.artwork) {
      _syncTransition();
    }
  }

  @override
  void dispose() {
    _bakeEpoch++;
    _incomingOpacity.dispose();
    _progress.dispose();
    _currentImage?.dispose();
    _currentImage = null;
    _outgoingImage?.dispose();
    _outgoingImage = null;
    _disposeArtworkResolution();
    super.dispose();
  }

  void _onStatusChanged(AnimationStatus status) {
    if (status == AnimationStatus.completed &&
        _outgoingKey != null &&
        mounted) {
      setState(_clearOutgoing);
    }
  }

  void _clearOutgoing() {
    _outgoingImage?.dispose();
    _outgoingImage = null;
    _outgoingKey = null;
  }

  ({String? key, ui.Image? image, bool pending}) _resolveTargetSync() {
    _baking = false;
    if (!widget.enabled) {
      return (key: null, image: null, pending: false);
    }
    final bytes = _bytes;
    final loadedKey = _loadedKey;
    if (bytes != null && loadedKey != null) {
      final key = 'bytes:$loadedKey:${widget.placement.name}';
      final cached = _AmbientImageCache.peekClone(key);
      if (cached != null) return (key: key, image: cached, pending: false);
      _baking = true;
      unawaited(
        _bakeBytesAndTransition(
          epoch: ++_bakeEpoch,
          key: key,
          bytes: bytes,
          placement: widget.placement,
        ),
      );
      return (key: null, image: null, pending: true);
    }
    if (_resolving && !_resolvingRemote) {
      return (key: null, image: null, pending: true);
    }
    if (widget.demo && widget.artwork != null) {
      final key = 'demo:${widget.artwork}:${widget.placement.name}';
      final cached = _AmbientImageCache.peekClone(key);
      if (cached != null) return (key: key, image: cached, pending: false);
      final baked = _AmbientImageCache.bake(
        placement: widget.placement,
        demoArtwork: widget.artwork,
      );
      _AmbientImageCache.store(key, baked);
      return (key: key, image: baked.clone(), pending: false);
    }
    return (key: null, image: null, pending: false);
  }

  Future<void> _bakeBytesAndTransition({
    required int epoch,
    required String key,
    required Uint8List bytes,
    required AmbientBackdropPlacement placement,
  }) async {
    ui.Codec? codec;
    ui.Image? source;
    try {
      codec = await ui.instantiateImageCodec(bytes, targetWidth: 128);
      final frame = await codec.getNextFrame();
      source = frame.image;
      final baked = _AmbientImageCache.bake(
        placement: placement,
        sourceImage: source,
      );
      _AmbientImageCache.store(key, baked);
      if (!mounted || epoch != _bakeEpoch) return;
      _baking = false;
      final clone = baked.clone();
      setState(() => _applyTarget(key, clone));
    } on Object {
      if (!mounted || epoch != _bakeEpoch) return;
      _baking = false;
      setState(() => _applyTarget(null, null));
    } finally {
      source?.dispose();
      codec?.dispose();
    }
  }

  void _syncTransition() {
    ++_bakeEpoch;
    final target = _resolveTargetSync();
    if (target.pending || _baking) {
      // Keep the previous cover steady while the next cover loads or bakes so
      // transitions never dip through a dark frame before the crossfade begins.
      return;
    }
    _applyTarget(target.key, target.image);
  }

  void _applyTarget(String? key, ui.Image? image) {
    if (key == _currentKey) {
      image?.dispose();
      return;
    }

    final reduced = MediaQuery.disableAnimationsOf(context);
    if (reduced) {
      _progress.stop();
      _clearOutgoing();
      _currentImage?.dispose();
      _currentKey = key;
      _currentImage = image;
      _progress.value = key == null ? 0.0 : 1.0;
      return;
    }

    if (key != null && key == _outgoingKey) {
      // Reverse smoothly from the outgoing layer's current opacity rather than
      // discarding it (which dips through 0 on A -> null -> A) or pushing the
      // intermediate layer to full opacity (which flashes B on A -> B -> A).
      final targetIncomingOpacity = _outgoingOpacity.value.clamp(0.0, 1.0);
      final prevCurrentKey = _currentKey;
      final prevCurrentImage = _currentImage;
      _currentKey = key;
      _currentImage = image ?? _outgoingImage;
      if (image != null) _outgoingImage?.dispose();
      _outgoingKey = prevCurrentKey;
      _outgoingImage = prevCurrentImage;
      final resumedFrom = _progressForCurveValue(
        _incomingOpacity.curve,
        targetIncomingOpacity,
      );
      unawaited(_progress.forward(from: resumedFrom));
      return;
    } else if (_progress.isAnimating &&
        _progress.value < 0.5 &&
        _outgoingImage != null) {
      // If interrupted early, keep the dominant outgoing layer rather than
      // flashing the barely visible intermediate cover.
      _currentImage?.dispose();
    } else {
      _clearOutgoing();
      _outgoingKey = _currentKey;
      _outgoingImage = _currentImage;
    }

    _currentKey = key;
    _currentImage = image;
    if (_outgoingKey == null && _currentKey == null) {
      _progress.value = 0.0;
      return;
    }
    unawaited(_progress.forward(from: 0.0));
  }

  static double _progressForCurveValue(Curve curve, double target) {
    if (target <= 0.0) return 0.0;
    if (target >= 1.0) return 1.0;
    var low = 0.0;
    var high = 1.0;
    for (var i = 0; i < 20; i++) {
      final mid = (low + high) * 0.5;
      if (curve.transform(mid) < target) {
        low = mid;
      } else {
        high = mid;
      }
    }
    return (low + high) * 0.5;
  }

  static Widget _buildLayer(String key, ui.Image image) => KeyedSubtree(
    key: ValueKey(key),
    child: RawImage(
      image: image,
      fit: BoxFit.cover,
      width: double.infinity,
      height: double.infinity,
      filterQuality: FilterQuality.low,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final outgoingKey = _outgoingKey;
    final outgoingImage = _outgoingImage;
    final currentKey = _currentKey;
    final currentImage = _currentImage;

    final Widget content;
    if (outgoingKey != null &&
        outgoingImage != null &&
        currentKey != null &&
        currentImage != null) {
      content = Stack(
        fit: StackFit.expand,
        children: [
          FadeTransition(
            opacity: _outgoingOpacity,
            child: _buildLayer(outgoingKey, outgoingImage),
          ),
          FadeTransition(
            opacity: _incomingOpacity,
            child: _buildLayer(currentKey, currentImage),
          ),
        ],
      );
    } else if (currentKey != null && currentImage != null) {
      content = FadeTransition(
        opacity: _incomingOpacity,
        child: _buildLayer(currentKey, currentImage),
      );
    } else if (outgoingKey != null && outgoingImage != null) {
      content = FadeTransition(
        opacity: _outgoingOpacity,
        child: _buildLayer(outgoingKey, outgoingImage),
      );
    } else {
      content = const SizedBox.shrink();
    }

    return IgnorePointer(child: ExcludeSemantics(child: content));
  }
}

final class _CoverPainter extends CustomPainter {
  const _CoverPainter(this.artwork);

  final int? artwork;

  static const _colors = <(Color, Color, Color, Color)>[
    (
      Color(0xFF462C41),
      Color(0xFFD687A0),
      Color(0xFF834A66),
      Color(0xFF211D34),
    ),
    (
      Color(0xFF28354E),
      Color(0xFFA1B1DA),
      Color(0xFF526589),
      Color(0xFF20293B),
    ),
    (
      Color(0xFF40596A),
      Color(0xFFDABC96),
      Color(0xFF2B4654),
      Color(0xFF1E2C36),
    ),
    (
      Color(0xFF52463E),
      Color(0xFFEAC595),
      Color(0xFF9A745C),
      Color(0xFF373638),
    ),
    (
      Color(0xFF31283F),
      Color(0xFFD09DCE),
      Color(0xFF78618F),
      Color(0xFF201B2C),
    ),
    (
      Color(0xFF344E47),
      Color(0xFFBACC9D),
      Color(0xFF688877),
      Color(0xFF24372E),
    ),
    (
      Color(0xFF364555),
      Color(0xFFFFAE82),
      Color(0xFFA97D6C),
      Color(0xFF272C41),
    ),
    (
      Color(0xFF624237),
      Color(0xFFDFAC74),
      Color(0xFF9D6357),
      Color(0xFF302D38),
    ),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final id = artwork;
    final paint = Paint();
    if (id == null) {
      canvas.drawRect(Offset.zero & size, paint..color = SonePalette.elevated);
      final edge = math.min(size.width, size.height);
      final center = Offset(size.width / 2, size.height / 2);
      paint
        ..color = SonePalette.dim
        ..style = PaintingStyle.stroke
        ..strokeWidth = edge * 0.024;
      canvas.drawCircle(center, edge * 0.23, paint);
      canvas.drawCircle(center, edge * 0.07, paint);
      canvas.drawLine(
        center.translate(0, -edge * 0.14),
        center.translate(edge * 0.09, -edge * 0.14),
        paint,
      );
      return;
    }

    final (base, light, middle, dark) = _colors[id % _colors.length];
    canvas.save();
    canvas.scale(size.width / 100, size.height / 100);
    canvas.clipRect(const Rect.fromLTWH(0, 0, 100, 100));
    canvas.drawRect(const Rect.fromLTWH(0, 0, 100, 100), paint..color = base);
    switch (id % 4) {
      case 2:
        _landscape(canvas, paint, light, middle, dark);
      case 1:
        _orbits(canvas, paint, light, middle, dark);
      case 0:
        _windows(canvas, paint, light, middle, dark);
      case 3:
        _stripes(canvas, paint, light, middle, dark);
    }
    canvas.restore();
  }

  void _landscape(
    Canvas canvas,
    Paint paint,
    Color light,
    Color middle,
    Color dark,
  ) {
    canvas.drawCircle(const Offset(51, 43), 27, paint..color = light);
    paint.color = middle;
    canvas.drawPath(
      Path()
        ..moveTo(0, 71)
        ..cubicTo(16, 58, 24, 54, 39, 63)
        ..cubicTo(55, 71, 65, 79, 76, 75)
        ..cubicTo(86, 72, 96, 58, 100, 53)
        ..lineTo(100, 100)
        ..lineTo(0, 100)
        ..close(),
      paint,
    );
    paint.color = dark;
    canvas.drawPath(
      Path()
        ..moveTo(0, 82)
        ..cubicTo(18, 72, 34, 78, 49, 86)
        ..cubicTo(65, 92, 81, 82, 100, 74)
        ..lineTo(100, 100)
        ..lineTo(0, 100)
        ..close(),
      paint,
    );
  }

  void _orbits(
    Canvas canvas,
    Paint paint,
    Color light,
    Color middle,
    Color dark,
  ) {
    canvas.drawCircle(const Offset(50, 50), 33, paint..color = dark);
    canvas.drawCircle(const Offset(50, 50), 21, paint..color = middle);
    canvas.drawCircle(const Offset(50, 50), 9.5, paint..color = light);
  }

  void _windows(
    Canvas canvas,
    Paint paint,
    Color light,
    Color middle,
    Color dark,
  ) {
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(20, 17, 60, 66),
        const Radius.circular(6),
      ),
      paint..color = dark,
    );
    canvas.drawCircle(const Offset(50, 42), 18, paint..color = light);
    canvas.drawRect(const Rect.fromLTWH(20, 62, 60, 21), paint..color = middle);
  }

  void _stripes(
    Canvas canvas,
    Paint paint,
    Color light,
    Color middle,
    Color dark,
  ) {
    canvas.save();
    canvas.translate(50, 50);
    canvas.rotate(-0.42);
    canvas.drawRect(
      const Rect.fromLTWH(-72, -14, 144, 28),
      paint..color = middle,
    );
    canvas.drawRect(const Rect.fromLTWH(-72, 22, 144, 22), paint..color = dark);
    canvas.drawCircle(const Offset(12, -24), 13, paint..color = light);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CoverPainter old) => old.artwork != artwork;
}

/// Resolves the active accent [Color] from [prefs] and the current track's
/// artwork (when [AccentPrefs.followArtwork] is enabled), rebuilding [builder].
final class ArtworkAccentObserver extends StatefulWidget {
  const ArtworkAccentObserver({
    required this.prefs,
    required this.demo,
    required this.artwork,
    required this.localPath,
    required this.title,
    required this.artist,
    required this.album,
    required this.builder,
    super.key,
  });

  final AccentPrefs prefs;
  final bool demo;
  final int? artwork;
  final String? localPath;
  final String title;
  final String artist;
  final String album;
  final Widget Function(BuildContext context, Color accent) builder;

  @override
  State<ArtworkAccentObserver> createState() => _ArtworkAccentObserverState();
}

final class _ArtworkAccentObserverState extends State<ArtworkAccentObserver>
    with _ArtworkResolutionMixin<ArtworkAccentObserver> {
  int _extractEpoch = 0;
  Color? _artworkAccent;

  @override
  String? get _targetLocalPath =>
      widget.prefs.followArtwork ? widget.localPath : null;

  @override
  String get _targetTitle => widget.prefs.followArtwork ? widget.title : '';

  @override
  String get _targetArtist => widget.prefs.followArtwork ? widget.artist : '';

  @override
  String get _targetAlbum => widget.prefs.followArtwork ? widget.album : '';

  @override
  bool get _targetPriority => false;

  @override
  void _onArtworkResolved() => _resolveAccent();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncDependencies();
    _resolveAccent();
  }

  @override
  void didUpdateWidget(covariant ArtworkAccentObserver oldWidget) {
    super.didUpdateWidget(oldWidget);
    final trackChanged =
        oldWidget.localPath != widget.localPath ||
        oldWidget.title != widget.title ||
        oldWidget.artist != widget.artist ||
        oldWidget.album != widget.album;
    final followChanged =
        oldWidget.prefs.followArtwork != widget.prefs.followArtwork;
    if (trackChanged || followChanged) {
      _resetArtworkResolution();
      _resolveAccent();
    } else if (oldWidget.demo != widget.demo ||
        oldWidget.artwork != widget.artwork ||
        oldWidget.prefs.preset != widget.prefs.preset) {
      _resolveAccent();
    }
  }

  @override
  void dispose() {
    _extractEpoch++;
    _disposeArtworkResolution();
    super.dispose();
  }

  void _resolveAccent() {
    final epoch = ++_extractEpoch;
    if (!widget.prefs.followArtwork) {
      _setArtworkAccent(null);
      return;
    }
    final bytes = _bytes;
    final loadedKey = _loadedKey;
    if (bytes != null && loadedKey != null) {
      final cached = _ArtworkAccentCache.peek(loadedKey);
      if (cached.hit) {
        _setArtworkAccent(cached.color);
        return;
      }
      unawaited(_extractFromBytes(epoch, loadedKey, bytes));
      return;
    }
    if (widget.demo && widget.artwork != null) {
      final palette =
          _CoverPainter._colors[widget.artwork! % _CoverPainter._colors.length];
      _setArtworkAccent(normalizeArtworkAccent(palette.$2));
      return;
    }
    _setArtworkAccent(null);
  }

  Future<void> _extractFromBytes(int epoch, String key, Uint8List bytes) async {
    final extracted = await extractArtworkAccent(bytes);
    _ArtworkAccentCache.store(key, extracted);
    if (!mounted || epoch != _extractEpoch) return;
    _setArtworkAccent(extracted);
  }

  void _setArtworkAccent(Color? color) {
    if (_artworkAccent?.toARGB32() == color?.toARGB32()) return;
    if (mounted) {
      setState(() => _artworkAccent = color);
    } else {
      _artworkAccent = color;
    }
  }

  @override
  Widget build(BuildContext context) {
    final effectiveAccent = widget.prefs.followArtwork && _artworkAccent != null
        ? _artworkAccent!
        : Color(widget.prefs.preset.argb);
    return widget.builder(context, effectiveAccent);
  }
}
