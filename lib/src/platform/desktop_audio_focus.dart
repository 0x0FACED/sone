import 'dart:async';

import '../playback.dart';

/// Desktop audio activity is advisory: playback never depends on a grant.
/// Linux pushes route snapshots directly; Windows and macOS stream activity
/// from the runner only while we have playback focus.
final class DesktopAudioFocus implements PlaybackFocus {
  DesktopAudioFocus({Stream<bool>? activity}) : _activity = activity;

  // libmpv uses a cubic master volume scale: 0.7³ is about -9 dB.
  @override
  double get duckVolumeFactor => 0.7;

  final Stream<bool>? _activity;
  final _events = StreamController<PlaybackFocusEvent>.broadcast(sync: true);
  StreamSubscription<bool>? _subscription;
  bool _active = false;
  bool _ducked = false;

  @override
  Stream<PlaybackFocusEvent> get interruptions => _events.stream;

  void update(bool ducked) {
    if (!_active || _ducked == ducked) return;
    _ducked = ducked;
    _events.add(ducked ? PlaybackFocusEvent.duck : PlaybackFocusEvent.restore);
  }

  @override
  Future<bool> request(bool Function() canStart) async {
    if (!canStart()) return false;
    _active = true;
    _subscription ??= _activity?.listen(
      update,
      onError: (Object error) => update(false),
      onDone: () => update(false),
    );
    return true;
  }

  @override
  Future<void> abandon() async {
    _active = false;
    _ducked = false;
    final subscription = _subscription;
    _subscription = null;
    await subscription?.cancel();
  }
}
