import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:media_kit/media_kit.dart';

import '../equalizer.dart';
import '../playback.dart';

final class MediaKitAudioEngine
    implements
        CrossfadeAudioEngine,
        EqualizerAudioEngine,
        PlaybackRateAudioEngine {
  MediaKitAudioEngine({bool deferInitialization = false}) {
    _primary = _createSlot();
    _active = _primary;
    if (!deferInitialization) {
      _primary.ensurePlayer();
    }
  }

  static const _confirmationTimeout = Duration(seconds: 8);
  static const _fadeTick = Duration(milliseconds: 25);
  static const _eqThrottle = Duration(milliseconds: 75);
  static const _preparedSessionTag = -1;

  final _events = StreamController<AudioEvent>.broadcast(sync: true);
  late final _PlayerSlot _primary;
  _PlayerSlot? _secondary;
  late _PlayerSlot _active;
  _PlayerSlot? _incoming;
  int? _incomingSession;
  _PlayerSlot? _prepared;
  String? _preparedPath;
  _FadeSession? _fade;
  double _volume = 1;
  double _rate = 1;
  EqualizerPrefs _equalizer = EqualizerPrefs();
  EqualizerPrefs _appliedEqualizer = EqualizerPrefs();
  Timer? _eqCooldown;
  bool _eqDirty = false;
  bool _disposed = false;

  static const double maxFallbackVolume = 200.0;

  /// Combines crossfade linear [gain] and active equalizer preamp into a single
  /// `libmpv` `volume-gain` value in dB (clamped to mpv's default [-96, 12]).
  static double combineVolumeGainDb(double gain, EqualizerPrefs equalizer) {
    final fadeDb = _PlayerSlot._gainToDb(gain);
    final preampDb = equalizer.enabled ? equalizer.preampDb : 0.0;
    return (fadeDb + preampDb).clamp(-96.0, 12.0).toDouble();
  }

  /// Combines [masterVolume], crossfade linear [gain], and active equalizer
  /// preamp into `libmpv`'s cubic `volume` scale (`amp = (volume / 100)^3`)
  /// for `libmpv` builds older than 0.39.0 without `volume-gain`.
  static double combineCubicVolume(
    double masterVolume,
    double gain,
    EqualizerPrefs equalizer,
  ) {
    final master = masterVolume.clamp(0.0, 1.0).toDouble();
    final linearGain = gain.clamp(0.0, 1.0).toDouble();
    if (master <= 0.0 || linearGain <= 0.0) return 0.0;
    final preampDb = equalizer.enabled ? equalizer.preampDb : 0.0;
    final preampLinear = math.pow(10.0, preampDb / 20.0).toDouble();
    final ampScale = linearGain * preampLinear;
    final volume = 100.0 * master * math.pow(ampScale, 1.0 / 3.0).toDouble();
    return volume.clamp(0.0, maxFallbackVolume).toDouble();
  }

  /// Computes equal-power `(inGain, outGain)` for normalized progress [progress]
  /// in `[0, 1]` using a standard `sin`/`cos` quarter-wave curve.
  static ({double inGain, double outGain}) crossfadeGains(double progress) {
    final t = progress.clamp(0.0, 1.0).toDouble();
    final angle = t * (math.pi / 2);
    return (inGain: math.sin(angle), outGain: math.cos(angle));
  }

  _PlayerSlot _createSlot() => _PlayerSlot(
    initialEqualizer: _equalizer,
    initialRate: _rate,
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
    if (identical(slot, _active)) {
      if (_incoming != null && _incomingSession != null) {
        _completeCrossfadeHandoff();
      } else if (session > 0) {
        _events.add(AudioEnded(session));
      }
    } else if (identical(slot, _incoming)) {
      unawaited(cancelCrossfade());
    }
  }

  void _onSlotFailed(_PlayerSlot slot, int session) {
    if (_disposed) return;
    if (identical(slot, _active)) {
      if (_incoming != null && _incomingSession != null) {
        _completeCrossfadeHandoff();
      } else if (session > 0) {
        _events.add(AudioFailed(session));
      }
    } else if (identical(slot, _incoming)) {
      unawaited(cancelCrossfade());
    } else if (identical(slot, _prepared)) {
      _prepared = null;
      _preparedPath = null;
    }
  }

  @override
  Future<AudioProgress?> open(String localPath, int session) async {
    _stopFadeTimer();
    await cancelPrepared();
    await _stopIncomingSlot();
    return _active.open(
      localPath,
      session,
      masterVolume: _volume,
      gain: 1.0,
      equalizer: _equalizer,
    );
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
    if (identical(slot, _incoming)) {
      _stopFadeTimer();
      await _active.setGain(1.0);
      await _stopIncomingSlot();
    }
    _prepared = slot;
    _preparedPath = path;
    try {
      final progress = await slot.open(
        path,
        _preparedSessionTag,
        masterVolume: _volume,
        gain: 0.0,
        equalizer: _equalizer,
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
  Future<bool> startCrossfade(
    String localPath,
    int nextSession,
    Duration duration,
  ) async {
    if (_disposed) return false;
    final path = File(localPath).absolute.path;
    final _PlayerSlot incoming;

    if (_prepared != null && _preparedPath == path && _prepared!.isReady) {
      incoming = _prepared!;
      _prepared = null;
      _preparedPath = null;
      incoming.assignSession(nextSession);
      await incoming.setMasterVolume(_volume);
    } else {
      await cancelPrepared();
      if (_disposed) return false;
      final candidate = _idleSlotForNext();
      if (identical(candidate, _incoming)) {
        _stopFadeTimer();
        await _active.setGain(1.0);
        await _stopIncomingSlot();
      }
      incoming = candidate;
      final progress = await incoming.open(
        path,
        nextSession,
        masterVolume: _volume,
        gain: 0.0,
        equalizer: _equalizer,
      );
      if (progress == null || _disposed) return false;
    }

    _stopFadeTimer();
    await _stopIncomingSlot();
    _incoming = incoming;
    _incomingSession = nextSession;

    await incoming.setGain(0.0);
    await incoming.play();
    if (duration <= Duration.zero) {
      _completeCrossfadeHandoff();
    } else {
      _startFade(duration);
    }
    return true;
  }

  @override
  Future<void> cancelCrossfade() async {
    await cancelPrepared();
    _stopFadeTimer();
    await _stopIncomingSlot();
    await _active.setGain(1.0);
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
    // Equal-power quarter-wave curve so incoming track rises smoothly from
    // the start of the overlap while total acoustic power stays constant.
    final gains = crossfadeGains(t);
    final inGain = gains.inGain;
    final outGain = gains.outGain;
    fade.inGain = inGain;
    fade.outGain = outGain;

    unawaited(_active.setGain(outGain));
    final incoming = _incoming;
    if (incoming != null) {
      unawaited(incoming.setGain(inGain));
    }
    if (t >= 1.0) {
      _completeCrossfadeHandoff();
    }
  }

  void _completeCrossfadeHandoff() {
    if (_disposed) return;
    final oldActive = _active;
    final incoming = _incoming;
    final nextSession = _incomingSession;
    if (incoming == null || nextSession == null) return;

    final oldSession = oldActive.sessionId;
    _stopFadeTimer();
    _incoming = null;
    _incomingSession = null;
    _active = incoming;

    final progress = incoming.promoteActive(nextSession);
    unawaited(incoming.setGain(1.0));
    oldActive.cancelPending();
    unawaited(oldActive.stop());

    if (oldSession != null && oldSession > 0) {
      _events.add(AudioCrossfadeCompleted(oldSession, nextSession, progress));
    }
  }

  Future<void> _stopIncomingSlot() async {
    final incoming = _incoming;
    _incoming = null;
    _incomingSession = null;
    if (incoming == null) return;
    incoming.cancelPending();
    await incoming.stop();
  }

  @override
  Future<void> play() async {
    await _active.play();
    final incoming = _incoming;
    if (incoming != null) await incoming.play();
    _resumeFade();
  }

  @override
  Future<void> pause() async {
    _pauseFade();
    await _active.pause();
    final incoming = _incoming;
    if (incoming != null) await incoming.pause();
  }

  @override
  Future<void> stop() async {
    _stopFadeTimer();
    await cancelPrepared();
    await _stopIncomingSlot();
    await _active.stop();
  }

  @override
  Future<Duration?> seek(Duration position) async {
    _stopFadeTimer();
    await _stopIncomingSlot();
    await _active.setGain(1.0);
    return _active.seek(position);
  }

  @override
  Future<void> setVolume(double volume) async {
    _volume = volume;
    await _active.setMasterVolume(_volume);
    final incoming = _incoming;
    if (incoming != null) {
      await incoming.setMasterVolume(_volume);
    }
    final prepared = _prepared;
    if (prepared != null) {
      await prepared.setMasterVolume(_volume);
    }
  }

  @override
  Future<void> setRate(double rate) async {
    if (_disposed) return;
    _rate = rate;
    await Future.wait([
      _primary.setRate(rate),
      if (_secondary != null) _secondary!.setRate(rate),
    ]);
  }

  @override
  Future<void> setEqualizer(EqualizerPrefs prefs) async {
    if (_disposed) return;
    _equalizer = prefs;
    if (_eqCooldown != null) {
      _eqDirty = true;
      return;
    }
    await _flushEqualizer();
    if (_disposed) return;
    _eqCooldown = Timer(_eqThrottle, () {
      _eqCooldown = null;
      if (_disposed || !_eqDirty) return;
      _eqDirty = false;
      unawaited(_flushEqualizer());
    });
  }

  Future<void> _flushEqualizer() async {
    if (_disposed) return;
    final next = _equalizer;
    if (next == _appliedEqualizer) return;
    _appliedEqualizer = next;
    await Future.wait([
      _primary.setEqualizer(next),
      if (_secondary != null) _secondary!.setEqualizer(next),
    ]);
  }

  @override
  void cancelPending() {
    _stopFadeTimer();
    _prepared?.cancelPending();
    _prepared = null;
    _preparedPath = null;
    _active.cancelPending();
    _incoming?.cancelPending();
    _incomingSession = null;
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    _eqCooldown?.cancel();
    _eqCooldown = null;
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
    required EqualizerPrefs initialEqualizer,
    required double initialRate,
    required this.onProgress,
    required this.onEnded,
    required this.onFailed,
  }) : _equalizer = initialEqualizer,
       _rate = initialRate;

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
  Duration _lastPosition = Duration.zero;
  bool _seekable = false;
  bool _supportsVolumeGain = false;
  double _gain = 1.0;
  double _masterVolume = 1.0;
  double _rate;
  EqualizerPrefs _equalizer;
  String _lastSetAfSpec = '';
  bool _filterMounted = false;
  final List<double> _mountedBands = List<double>.filled(
    EqualizerPrefs.bandCount,
    0.0,
  );
  _OpenRequest? _opening;
  Completer<Duration?>? _seeking;

  int? get sessionId => _session;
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
    final volumeGainValue = await _player.getProperty('volume-gain');
    _supportsVolumeGain = double.tryParse(volumeGainValue.trim()) != null;
    if (!_supportsVolumeGain) {
      await _player.setProperty(
        'volume-max',
        MediaKitAudioEngine.maxFallbackVolume.toInt().toString(),
      );
    }
    await _applyVolumeAndGain();
    await _mountFilter();
    await _player.observeProperty('seeking', _onSeekingChanged);
    await _player.observeProperty('idle-active', (value) async {
      if (value == 'yes' && _session != null) _onError();
    });
  }

  Future<void> _applyVolumeAndGain() async {
    if (_supportsVolumeGain) {
      await _applyMasterVolume();
      await _applyGain();
    } else {
      await _applyFallbackVolume();
    }
  }

  Future<void> _applyFallbackVolume() async {
    final native = _native;
    if (native == null) return;
    final volume = MediaKitAudioEngine.combineCubicVolume(
      _masterVolume,
      _gain,
      _equalizer,
    );
    await native.command(['set', 'volume', volume.toStringAsFixed(2)]);
  }

  Future<void> _applyMasterVolume() async {
    final native = _native;
    if (native == null) return;
    if (!_supportsVolumeGain) {
      await _applyFallbackVolume();
      return;
    }
    await native.setVolume((_masterVolume * 100).clamp(0.0, 100.0));
  }

  Future<void> _applyGain() async {
    final native = _native;
    if (native == null) return;
    if (!_supportsVolumeGain) {
      await _applyFallbackVolume();
      return;
    }
    final totalDb = MediaKitAudioEngine.combineVolumeGainDb(_gain, _equalizer);
    await native.command(['set', 'volume-gain', totalDb.toStringAsFixed(2)]);
  }

  static double _gainToDb(double gain) {
    if (gain <= 0.0001) return -96.0;
    final db = 20.0 * math.log(gain) / math.ln10;
    return db.clamp(-96.0, 0.0);
  }

  Future<void> setEqualizer(EqualizerPrefs next) async {
    final prev = _equalizer;
    _equalizer = next;
    final native = _native;
    if (native == null) return;

    final prevPreamp = prev.enabled ? prev.preampDb : 0.0;
    final nextPreamp = next.enabled ? next.preampDb : 0.0;
    if ((prevPreamp - nextPreamp).abs() >= 0.05) {
      await _applyGain();
    }

    // Without a live stream or when toggling enable state, replace `af` cleanly.
    if (!next.enabled || !prev.enabled || !_filterMounted || _session == null) {
      if (_lastSetAfSpec != next.buildMpvFilter()) {
        await _mountFilter();
      }
      return;
    }

    // Live in-place coefficient update: update only changed bands via
    // `af-command` so libmpv keeps its filter state and avoids audible clicks.
    for (var i = 0; i < EqualizerPrefs.bandCount; i++) {
      final gain = next.bands[i];
      if ((gain - _mountedBands[i]).abs() < 0.05) continue;
      await native.command([
        'af-command',
        EqualizerPrefs.bandFilterLabel(i),
        'gain',
        gain.toStringAsFixed(1),
        'equalizer',
      ]);
      _mountedBands[i] = gain;
    }
  }

  Future<void> _mountFilter() async {
    final native = _native;
    if (native == null) return;
    final spec = _equalizer.buildMpvFilter();
    await native.command(['set', 'af', spec]);
    _lastSetAfSpec = spec;
    _filterMounted = _equalizer.enabled;
    for (var i = 0; i < EqualizerPrefs.bandCount; i++) {
      _mountedBands[i] = _equalizer.enabled ? _equalizer.bands[i] : 0.0;
    }
  }

  Future<AudioProgress?> open(
    String localPath,
    int session, {
    required double masterVolume,
    required double gain,
    required EqualizerPrefs equalizer,
  }) async {
    final request = _OpenRequest();
    _opening = request;
    _masterVolume = masterVolume;
    _gain = gain;
    _equalizer = equalizer;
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
      await _applyVolumeAndGain();
      if (!identical(_opening, request)) return null;
      await _applyRate();
      if (!identical(_opening, request)) return null;
      if (_lastSetAfSpec != _equalizer.buildMpvFilter()) {
        await _mountFilter();
        if (!identical(_opening, request)) return null;
      }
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
      _lastPosition = position ?? Duration.zero;
      _seekable = seekable;
      return AudioProgress(session, _lastPosition, _duration, seekable);
    } finally {
      if (identical(_opening, request)) _opening = null;
    }
  }

  void assignSession(int nextSession) {
    _session = nextSession;
    _lastPosition = Duration.zero;
  }

  AudioProgress promoteActive(int nextSession) {
    _session = nextSession;
    return AudioProgress(nextSession, _lastPosition, _duration, _seekable);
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
    _lastPosition = state.position;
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
    _lastPosition = Duration.zero;
    _gain = 1.0;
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

  Future<void> setMasterVolume(double masterVolume) async {
    _masterVolume = masterVolume;
    await _applyMasterVolume();
  }

  Future<void> setRate(double rate) async {
    _rate = rate;
    await _applyRate();
  }

  Future<void> _applyRate() async {
    final native = _native;
    if (native == null) return;
    await native.setRate(_rate);
  }

  Future<void> setGain(double gain) async {
    _gain = gain;
    await _applyGain();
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
