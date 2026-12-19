import 'dart:async';

import '../playback.dart';

/// Silent transport used by the explicitly enabled design fixture only.
final class DemoAudioEngine implements PlaybackRateAudioEngine {
  static String pathFor(Duration duration) =>
      duration.inMicroseconds.toString();

  final _events = StreamController<AudioEvent>.broadcast();
  final _clock = Stopwatch();
  Timer? _ticker;
  int? _session;
  Duration _duration = Duration.zero;
  Duration _anchor = Duration.zero;
  double _rate = 1.0;

  @override
  Stream<AudioEvent> get events => _events.stream;

  @override
  Future<AudioProgress> open(String localPath, int session) async {
    _session = session;
    _duration = Duration(microseconds: int.parse(localPath));
    _anchor = Duration.zero;
    return AudioProgress(session, _anchor, _duration, true);
  }

  Duration get _position {
    final elapsed = _anchor + _clock.elapsed * _rate;
    return elapsed < _duration ? elapsed : _duration;
  }

  @override
  Future<void> play() async {
    if (_ticker != null || _session == null) return;
    _clock.start();
    _ticker = Timer.periodic(const Duration(milliseconds: 400), (_) {
      final session = _session;
      if (session == null) return;
      final position = _position;
      if (position < _duration) {
        _events.add(AudioProgress(session, position, _duration, true));
      } else {
        _pauseClock();
        _events.add(AudioEnded(session));
      }
    });
  }

  void _pauseClock() {
    _anchor = _position;
    _ticker?.cancel();
    _ticker = null;
    _clock
      ..stop()
      ..reset();
  }

  @override
  Future<void> pause() async {
    _pauseClock();
    if (_session case final session?) {
      _events.add(AudioProgress(session, _anchor, _duration, true));
    }
  }

  @override
  void cancelPending() {
    _session = null;
    _pauseClock();
  }

  @override
  Future<void> stop() async {
    cancelPending();
    _anchor = Duration.zero;
  }

  @override
  Future<Duration?> seek(Duration position) async {
    if (_session == null) return null;
    _anchor = position;
    _clock.reset();
    return position;
  }

  // The fixture has no sound; volume is still exposed by PlaybackController.
  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setRate(double rate) async {
    if (_session != null) {
      _anchor = _position;
      _clock.reset();
    }
    _rate = rate;
  }

  @override
  Future<void> dispose() async {
    cancelPending();
    await _events.close();
  }
}
