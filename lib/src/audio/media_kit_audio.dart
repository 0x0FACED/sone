import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:media_kit/media_kit.dart';

import '../playback.dart';

final class MediaKitAudioEngine implements CrossfadeAudioEngine {
  MediaKitAudioEngine({bool deferInitialization = false}) {
    _primary = _createSlot();
    _active = _primary;
    if (!deferInitialization) {
      _primary.ensurePlayer();
    }
  }

  static const _confirmationTimeout = Duration(seconds: 8);
  static const _fadeTick = Duration(milliseconds: 35);
  static const _preparedSessionTag = -1;

  final _events = StreamController<AudioEvent>.broadcast();
  late final _PlayerSlot _primary;
  _PlayerSlot? _secondary;
  late _PlayerSlot _active;
  _PlayerSlot? _fading;
  _PlayerSlot? _prepared;
  String? _preparedPath;
  _FadeSession? _fade;
  double _volume = 1;
  bool _disposed = false;

  _PlayerSlot _createSlot() => _PlayerSlot(
    onProgress: _onSlotProgress,
    onEnded: _onSlotEnded,
    onFailed: _onSlotFailed,
  );

  _PlayerSlot _idleSlotForNext() {
    final secondary = _secondary ??= _createSlot();
    return identical(_active, _primary) ? secondary : _primary;
  }

  @override
  Stream<AudioEvent> get events => _events.stream;

  void _onSlotProgress(
    _PlayerSlot slot,
    int session,
    Duration position,
    Duration duration,
    bool seekable,
  ) {
    if (_disposed || !identical(slot, _active) || session <= 0) return;
    _events.add(AudioProgress(session, position, duration, seekable));
  }

  void _onSlotEnded(_PlayerSlot slot, int session) {
    if (_disposed) return;
    if (identical(slot, _active) && session > 0) {
      _events.add(AudioEnded(session));
    } else if (identical(slot, _fading)) {
      unawaited(_stopFadingSlot());
    }
  }

  void _onSlotFailed(_PlayerSlot slot, int session) {
    if (_disposed) return;
    if (identical(slot, _active) && session > 0) {
      _events.add(AudioFailed(session));
    } else if (identical(slot, _fading)) {
      unawaited(_stopFadingSlot());
    } else if (identical(slot, _prepared)) {
      _prepared = null;
      _preparedPath = null;
    }
  }

  @override
  Future<AudioProgress?> open(String localPath, int session) async {
    _stopFadeTimer();
    await cancelPrepared();
    await _stopFadingSlot();
    return _active.open(localPath, session, masterVolume: _volume, gain: 1.0);
  }

  @override
  Future<bool> prepareNext(String localPath) async {
    if (_disposed) return false;
    final path = File(localPath).absolute.path;
    if (await FileSystemEntity.type(path) != FileSystemEntityType.file) {
      return false;
    }
    if (_disposed) return false;
    if (_prepared != null && _preparedPath == path && _prepared!.isReady) {
      return true;
    }
    await cancelPrepared();
    if (_disposed) return false;
    final slot = _idleSlotForNext();
    if (identical(slot, _fading)) {
      _stopFadeTimer();
      await _active.setGain(_volume, 1.0);
      await _stopFadingSlot();
    }
    _prepared = slot;
    _preparedPath = path;
    try {
      final progress = await slot.open(
        path,
        _preparedSessionTag,
        masterVolume: _volume,
        gain: 0.0,
      );
      if (_disposed ||
          !identical(_prepared, slot) ||
          _preparedPath != path ||
          progress == null) {
        if (identical(_prepared, slot)) {
          _prepared = null;
          _preparedPath = null;
        }
        await slot.stop();
        return false;
      }
      return true;
    } catch (_) {
      if (identical(_prepared, slot)) {
        _prepared = null;
        _preparedPath = null;
      }
      await slot.stop();
      return false;
    }
  }

  @override
  Future<void> cancelPrepared() async {
    final slot = _prepared;
    _prepared = null;
    _preparedPath = null;
    if (slot == null) return;
    slot.cancelPending();
    await slot.stop();
  }

  @override
  Future<AudioProgress?> crossfadeTo(
    String localPath,
    int nextSession,
    Duration duration,
  ) async {
    if (_disposed) return null;
    final path = File(localPath).absolute.path;
    final _PlayerSlot incoming;
    final AudioProgress? progress;

    if (_prepared != null && _preparedPath == path && _prepared!.isReady) {
      incoming = _prepared!;
      _prepared = null;
      _preparedPath = null;
      progress = incoming.promotePrepared(nextSession);
    } else {
      await cancelPrepared();
      if (_disposed) return null;
      final candidate = _idleSlotForNext();
      if (identical(candidate, _fading)) {
        _stopFadeTimer();
        await _active.setGain(_volume, 1.0);
        await _stopFadingSlot();
      }
      incoming = candidate;
      progress = await incoming.open(
        path,
        nextSession,
        masterVolume: _volume,
        gain: 0.0,
      );
      if (progress == null || _disposed) return null;
    }

    _stopFadeTimer();
    await _stopFadingSlot();
    final outgoing = _active;
    _active = incoming;
    _fading = outgoing;

    await incoming.setGain(_volume, 0.0);
    await incoming.play();
    if (duration <= Duration.zero) {
      await incoming.setGain(_volume, 1.0);
      await _stopFadingSlot();
    } else {
      _startFade(duration);
    }
    return progress;
  }

  @override
  Future<void> cancelCrossfade() async {
    await cancelPrepared();
    _stopFadeTimer();
    await _active.setGain(_volume, 1.0);
    await _stopFadingSlot();
  }

  void _startFade(Duration duration) {
    _stopFadeTimer();
    final fade = _fade = _FadeSession(duration);
    fade.clock.start();
    fade.timer = Timer.periodic(_fadeTick, (_) => _tickFade(fade));
  }

  void _pauseFade() {
    final fade = _fade;
    if (fade == null || fade.paused) return;
    fade.elapsedBeforePause += fade.clock.elapsed;
    fade.clock
      ..stop()
      ..reset();
    fade.timer?.cancel();
    fade.timer = null;
    fade.paused = true;
  }

  void _resumeFade() {
    final fade = _fade;
    if (fade == null || !fade.paused) return;
    fade.paused = false;
    fade.clock.start();
    fade.timer = Timer.periodic(_fadeTick, (_) => _tickFade(fade));
  }

  void _stopFadeTimer() {
    final fade = _fade;
    _fade = null;
    if (fade == null) return;
    fade.timer?.cancel();
    fade.clock.stop();
  }

  void _tickFade(_FadeSession fade) {
    if (_disposed || !identical(_fade, fade) || fade.paused) return;
    final elapsed = fade.elapsedBeforePause + fade.clock.elapsed;
    final t = (elapsed.inMicroseconds / fade.total.inMicroseconds).clamp(
      0.0,
      1.0,
    );
    final angle = t * (math.pi / 2);
    final inGain = math.sin(angle);
    final outGain = math.cos(angle);
    fade.inGain = inGain;
    fade.outGain = outGain;

    unawaited(_active.setGain(_volume, inGain));
    final fading = _fading;
    if (fading != null) {
      unawaited(fading.setGain(_volume, outGain));
    }
    if (t >= 1.0) {
      _stopFadeTimer();
      unawaited(_active.setGain(_volume, 1.0));
      unawaited(_stopFadingSlot());
    }
  }

  Future<void> _stopFadingSlot() async {
    final fading = _fading;
    _fading = null;
    if (fading == null) return;
    fading.cancelPending();
    await fading.stop();
  }

  @override
  Future<void> play() async {
    await _active.play();
    final fading = _fading;
    if (fading != null) await fading.play();
    _resumeFade();
  }

  @override
  Future<void> pause() async {
    _pauseFade();
    await _active.pause();
    final fading = _fading;
    if (fading != null) await fading.pause();
  }

  @override
  Future<void> stop() async {
    _stopFadeTimer();
    await cancelPrepared();
    await _stopFadingSlot();
    await _active.stop();
  }

  @override
  Future<Duration?> seek(Duration position) async {
    _stopFadeTimer();
    await _active.setGain(_volume, 1.0);
    await _stopFadingSlot();
    return _active.seek(position);
  }

  @override
  Future<void> setVolume(double volume) async {
    _volume = volume;
    final fade = _fade;
    if (fade != null) {
      await _active.setGain(_volume, fade.inGain);
      final fading = _fading;
      if (fading != null) await fading.setGain(_volume, fade.outGain);
    } else {
      await _active.setGain(_volume, 1.0);
    }
  }

  @override
  void cancelPending() {
    _stopFadeTimer();
    _prepared?.cancelPending();
    _prepared = null;
    _preparedPath = null;
    _active.cancelPending();
    _fading?.cancelPending();
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    cancelPending();
    await Future.wait([
      _primary.dispose(),
      if (_secondary != null) _secondary!.dispose(),
    ]);
    await _events.close();
  }
}

final class _FadeSession {
  _FadeSession(this.total);

  final Duration total;
  final Stopwatch clock = Stopwatch();
  Duration elapsedBeforePause = Duration.zero;
  Timer? timer;
  bool paused = false;
  double inGain = 0.0;
  double outGain = 1.0;
}

final class _PlayerSlot {
  _PlayerSlot({
    required this.onProgress,
    required this.onEnded,
    required this.onFailed,
  });

  final void Function(
    _PlayerSlot slot,
    int session,
    Duration position,
    Duration duration,
    bool seekable,
  )
  onProgress;
  final void Function(_PlayerSlot slot, int session) onEnded;
  final void Function(_PlayerSlot slot, int session) onFailed;

  NativePlayer? _native;
  NativePlayer get _player => _native!;
  List<StreamSubscription<Object?>> _subscriptions = const [];
  Future<void>? _setup;
  int? _session;
  Duration _duration = Duration.zero;
  bool _seekable = false;
  double _gain = 1.0;
  double _masterVolume = 1.0;
  _OpenRequest? _opening;
  Completer<Duration?>? _seeking;

  bool get isReady => _session != null && _native != null;

  void ensurePlayer() {
    if (_native != null) return;
    final player = _native = _createPlayer();
    _subscriptions = [
      player.stream.error.listen((_) => _onError()),
      player.stream.position.listen((_) => _publishProgress()),
      player.stream.duration.listen((_) => _publishProgress()),
      player.stream.completed.listen((completed) {
        final session = _session;
        if (completed && session != null) onEnded(this, session);
      }),
    ];
  }

  static NativePlayer _createPlayer() {
    try {
      MediaKit.ensureInitialized();
      // Native libmpv disables user config files and media_kit disables video
      // decoding if no video controller is attached.
      return NativePlayer(
        configuration: const PlayerConfiguration(
          title: 'Sone',
          vo: 'null',
          protocolWhitelist: ['file'],
        ),
      );
    } catch (_) {
      throw const PlaybackException(
        'Could not initialize audio. Install the system libmpv library.',
      );
    }
  }

  Future<void> _initialize() async {
    // Track files are untrusted. Do not expand playlists, follow references,
    // or load companion files; they are not part of the controller's queue.
    await _player.setProperty('access-references', 'no');
    await _player.setProperty('autoload-files', 'no');
    await _player.setProperty('ytdl', 'no');
    await _player.setProperty('cache-on-disk', 'no');
    // The controller owns transitions and stops/reopens on completed. mpv's
    // default gapless mode signals EOF while the output still has queued PCM;
    // stopping then flushes the audible tail. Require a drained output before
    // media_kit forwards eof-reached, independent of duration/tag precision.
    await _player.setProperty('gapless-audio', 'no');
    if (Platform.isLinux) {
      await _player.setProperty('audio-client-name', 'Sone');
    }
    await _applyVolume();
    await _player.observeProperty('seeking', _onSeekingChanged);
    await _player.observeProperty('idle-active', (value) async {
      if (value == 'yes' && _session != null) _onError();
    });
  }

  Future<void> _applyVolume() async {
    final native = _native;
    if (native == null) return;
    await native.setVolume((_masterVolume * _gain * 100).clamp(0.0, 100.0));
  }

  Future<AudioProgress?> open(
    String localPath,
    int session, {
    required double masterVolume,
    required double gain,
  }) async {
    final request = _OpenRequest();
    _opening = request;
    _masterVolume = masterVolume;
    _gain = gain;
    try {
      final path = File(localPath).absolute.path;
      if (await FileSystemEntity.type(path) != FileSystemEntityType.file) {
        throw const PlaybackException('The downloaded audio file is missing.');
      }
      if (!identical(_opening, request)) return null;
      ensurePlayer();
      await (_setup ??= _initialize());
      if (!identical(_opening, request)) return null;
      await _player.pause();
      if (!identical(_opening, request)) return null;
      await _applyVolume();
      if (!identical(_opening, request)) return null;
      request.path = path;
      // Pass an absolute filename as a single libmpv command argument instead
      // of passing it through media_kit's temporary text playlist.
      await _player.command(['loadfile', path, 'replace']);
      final result = await request.result.future.timeout(
        MediaKitAudioEngine._confirmationTimeout,
      );
      if (!identical(_opening, request) || result == _OpenResult.canceled) {
        return null;
      }
      if (result == _OpenResult.failed || request.failed) {
        throw const PlaybackException('The audio file could not be decoded.');
      }
      final position = await _readTime('time-pos');
      final duration = await _readTime('duration');
      final seekable = await _player.getProperty('seekable') == 'yes';
      if (!identical(_opening, request)) return null;
      if (request.failed) {
        throw const PlaybackException('The audio file could not be decoded.');
      }
      _session = session;
      _duration = duration ?? Duration.zero;
      _seekable = seekable;
      return AudioProgress(
        session,
        position ?? Duration.zero,
        _duration,
        seekable,
      );
    } finally {
      if (identical(_opening, request)) _opening = null;
    }
  }

  AudioProgress promotePrepared(int nextSession) {
    _session = nextSession;
    return AudioProgress(nextSession, Duration.zero, _duration, _seekable);
  }

  Future<void> _onSeekingChanged(String value) async {
    if (value != 'no') return;
    final opening = _opening;
    final path = opening?.path;
    if (opening != null && path != null && !opening.result.isCompleted) {
      // mpv reports seeking=no after the first playback restart even while
      // paused. Require this specific file and an initialized audio output,
      // not just a successfully dispatched loadfile command.
      final loadedPath = await _player.getProperty('path');
      if (loadedPath != path) return;
      final rate = await _player.getProperty('audio-out-params/samplerate');
      if (!opening.result.isCompleted && (int.tryParse(rate) ?? 0) > 0) {
        opening.result.complete(_OpenResult.ready);
      }
      return;
    }
    final pending = _seeking;
    if (pending == null || pending.isCompleted) return;
    final position = await _readTime('time-pos');
    if (!pending.isCompleted && position != null) pending.complete(position);
  }

  void _onError() {
    // Discard upstream messages, which may contain local paths or media data.
    final opening = _opening;
    if (opening != null && opening.path != null) {
      opening.failed = true;
      if (!opening.result.isCompleted) {
        opening.result.complete(_OpenResult.failed);
      }
    } else if (_session case final session?) {
      onFailed(this, session);
    }
  }

  void _publishProgress() {
    final session = _session;
    if (session == null || _seeking != null) return;
    final state = _player.state;
    onProgress(this, session, state.position, state.duration, _seekable);
  }

  Future<Duration?> _readTime(String property) async {
    final seconds = double.tryParse(await _player.getProperty(property));
    if (seconds == null || !seconds.isFinite || seconds < 0) return null;
    final micros = seconds * Duration.microsecondsPerSecond;
    if (micros >= 0x7fffffffffffffff) return null;
    return Duration(microseconds: micros.round());
  }

  Future<void> play() async {
    final native = _native;
    if (native == null) return;
    await native.play();
  }

  Future<void> pause() async {
    final native = _native;
    if (native == null) return;
    await native.pause();
  }

  Future<void> stop() async {
    _session = null;
    _duration = Duration.zero;
    await _native?.stop();
  }

  Future<Duration?> seek(Duration position) async {
    final pending = _seeking = Completer<Duration?>();
    try {
      await _player.command([
        'seek',
        (position.inMicroseconds / Duration.microsecondsPerSecond)
            .toStringAsFixed(6),
        'absolute+exact',
      ]);
      return await pending.future.timeout(
        MediaKitAudioEngine._confirmationTimeout,
      );
    } finally {
      if (identical(_seeking, pending)) _seeking = null;
    }
  }

  Future<void> setGain(double masterVolume, double gain) async {
    _masterVolume = masterVolume;
    _gain = gain;
    await _applyVolume();
  }

  void cancelPending() {
    _session = null;
    final request = _opening;
    _opening = null;
    if (request != null && !request.result.isCompleted) {
      request.result.complete(_OpenResult.canceled);
    }
    final seek = _seeking;
    _seeking = null;
    if (seek != null && !seek.isCompleted) seek.complete(null);
  }

  Future<void> dispose() async {
    cancelPending();
    await Future.wait(
      _subscriptions.map((subscription) => subscription.cancel()),
    );
    await _native?.dispose();
  }
}

enum _OpenResult { ready, failed, canceled }

final class _OpenRequest {
  final result = Completer<_OpenResult>();
  String? path;
  bool failed = false;
}
