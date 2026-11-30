import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../local/audio_metadata.dart';
import '../local/local_library.dart';
import '../local/remote_artwork.dart';
import 'design.dart';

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
void invalidateTrackArtwork(String key) => _ArtworkCache.invalidate(key);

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

final class _TrackArtworkState extends State<TrackArtwork> {
  static const _crossfadeDuration = Duration(milliseconds: 180);

  Uint8List? _bytes;
  String? _loadedKey;
  String? _precachedKey;
  _ArtworkRequest? _request;
  _CancelToken? _remoteToken;
  RemoteArtworkResolver? _resolver;
  bool _lastRemoteEnabled = false;
  int _lastArtworkRevision = 0;
  int _artworkEpoch = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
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
      if (artworkRevised) _precachedKey = null;
      _releaseRequest();
      _cancelRemote();
      _syncArtwork();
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
      _releaseRequest();
      _cancelRemote();
      _syncArtwork();
    }
    _scheduleHiResPrecache();
  }

  @override
  void dispose() {
    _cancelRemote();
    _releaseRequest();
    super.dispose();
  }

  void _cancelRemote() {
    _remoteToken?.cancelled = true;
    _remoteToken = null;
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
    final path = widget.localPath;
    if (path != null) {
      final cached = _ArtworkCache.peek(path);
      if (cached.hit) {
        if (cached.bytes != null) {
          _bytes = cached.bytes;
          _loadedKey = path;
          return;
        }
        // Embedded art absent: fall through to remote metadata lookup if eligible.
        _tryRemoteFallback(epoch);
        return;
      }
      if (_resolver?.hasCustomArtwork(path) ?? false) {
        unawaited(_awaitCustomArtwork(epoch, path, _resolver!));
        return;
      }
      if (_resolver?.isKnownNoEmbedded(path) ?? false) {
        _ArtworkCache.store(path, null);
        _tryRemoteFallback(epoch);
        return;
      }
      final request = _ArtworkCache.acquire(path, priority: widget.priority);
      _request = request;
      if (request != null) {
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
      _ArtworkCache.store(path, custom);
      setState(() {
        _bytes = custom;
        _loadedKey = path;
      });
      _scheduleHiResPrecache();
      return;
    }
    if (resolver.isKnownNoEmbedded(path)) {
      _ArtworkCache.store(path, null);
      _tryRemoteFallback(epoch, notify: true);
      return;
    }
    final request = _ArtworkCache.acquire(path, priority: widget.priority);
    _request = request;
    if (request != null) {
      unawaited(_awaitLocalRequest(epoch, path, request));
    }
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
      setState(() {
        _bytes = bytes;
        _loadedKey = path;
      });
      _scheduleHiResPrecache();
      return;
    }
    // Only query remote artwork when the track has no embedded cover.
    _tryRemoteFallback(epoch, notify: true);
  }

  void _tryRemoteFallback(int epoch, {bool notify = false}) {
    final resolver = _resolver;
    if (resolver == null) return;
    final remoteKey = RemoteArtworkStore.buildCacheKey(
      title: widget.title,
      artist: widget.artist,
      album: widget.album,
    );
    if (remoteKey == null) return;
    final fullKey = 'remote:$remoteKey';
    final cached = _ArtworkCache.peek(fullKey);
    if (cached.hit && cached.bytes != null) {
      if (notify) {
        setState(() {
          _bytes = cached.bytes;
          _loadedKey = fullKey;
        });
        _scheduleHiResPrecache();
      } else {
        _bytes = cached.bytes;
        _loadedKey = fullKey;
      }
      return;
    }
    final token = _CancelToken();
    _remoteToken = token;
    unawaited(_awaitRemoteLookup(fullKey, resolver, epoch, token));
  }

  Future<void> _awaitRemoteLookup(
    String fullKey,
    RemoteArtworkResolver resolver,
    int epoch,
    _CancelToken token,
  ) async {
    final bytes = await resolver.resolveRemoteArtwork(
      title: widget.title,
      artist: widget.artist,
      album: widget.album,
      priority: widget.priority,
      isCancelled: () => token.cancelled,
    );
    if (!mounted || token.cancelled || epoch != _artworkEpoch) return;
    if (bytes != null) {
      _ArtworkCache.store(fullKey, bytes);
      setState(() {
        _bytes = bytes;
        _loadedKey = fullKey;
      });
      _scheduleHiResPrecache();
    }
  }

  @override
  Widget build(BuildContext context) {
    final animate =
        widget.crossfade && !MediaQuery.disableAnimationsOf(context);
    final placeholder = CustomPaint(
      key: animate ? ValueKey(widget.artwork) : null,
      painter: _CoverPainter(widget.artwork),
      child: const SizedBox.expand(),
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
      visual = Image(
        key: animate ? ValueKey(provider) : null,
        image: provider,
        fit: BoxFit.cover,
        gaplessPlayback: !widget.crossfade,
        filterQuality: FilterQuality.medium,
        frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
          if (wasSynchronouslyLoaded) return child;
          final Widget shown;
          if (frame != null) {
            shown = child;
          } else if (fallback != null) {
            shown = Image(
              image: fallback,
              fit: BoxFit.cover,
              filterQuality: FilterQuality.medium,
              frameBuilder: (_, innerChild, innerFrame, innerSync) =>
                  innerSync || innerFrame != null ? innerChild : placeholder,
            );
          } else {
            shown = placeholder;
          }
          if (!animate) return shown;
          // A slow decode can outlast the cover change. Fade its first frame
          // in as well, rather than abruptly replacing the preview.
          return AnimatedSwitcher(
            duration: _crossfadeDuration,
            child: KeyedSubtree(key: ValueKey(frame != null), child: shown),
          );
        },
        errorBuilder: (context, error, stackTrace) => placeholder,
      );
    } else {
      visual = placeholder;
    }

    final cover = IgnorePointer(
      child: ExcludeSemantics(
        child: ClipRRect(
          borderRadius: BorderRadius.circular(widget.radius),
          child: animate
              ? AnimatedSwitcher(duration: _crossfadeDuration, child: visual)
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
