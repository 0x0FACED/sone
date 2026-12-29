import 'dart:async';

import 'package:audio_session/audio_session.dart' as session;

import '../playback.dart';

final class AndroidAudioFocus implements PlaybackFocus {
  final _manager = session.AndroidAudioManager();
  final _events = StreamController<PlaybackFocusEvent>.broadcast(sync: true);
  bool _needsAbandon = false;
  ({Future<void> Function() promote, void Function() release})? _foreground;

  void bindForeground({
    required Future<void> Function() promote,
    required void Function() release,
  }) {
    _foreground = (promote: promote, release: release);
  }

  void unbindForeground() => _foreground = null;

  @override
  double get duckVolumeFactor => 0.2;

  @override
  Stream<PlaybackFocusEvent> get interruptions =>
      Stream<PlaybackFocusEvent>.multi((events) {
        final changes = _events.stream.listen(events.addSync);
        final noisy = _manager.becomingNoisyEventStream.listen(
          (_) => events.addSync(PlaybackFocusEvent.pause),
        );
        events.onCancel = () async {
          await changes.cancel();
          await noisy.cancel();
        };
      });

  @override
  Future<bool> request(bool Function() canStart) async {
    if (_needsAbandon) await abandon();
    var granted = false;
    try {
      final foreground = _foreground;
      if (foreground != null) await foreground.promote();
      if (!canStart()) return false;
      _needsAbandon = true;
      granted = await _manager.requestAudioFocus(
        session.AndroidAudioFocusRequest(
          gainType: session.AndroidAudioFocusGainType.gain,
          audioAttributes: const session.AndroidAudioAttributes(
            usage: session.AndroidAudioUsage.media,
            contentType: session.AndroidAudioContentType.music,
          ),
          // Opt out of Android 8+'s automatic ducking so our listener gets
          // LOSS_TRANSIENT_CAN_DUCK and can apply the chosen volume instead.
          willPauseWhenDucked: true,
          onAudioFocusChanged: (focus) {
            _events.add(switch (focus) {
              session.AndroidAudioFocus.gain => PlaybackFocusEvent.restore,
              session.AndroidAudioFocus.lossTransientCanDuck =>
                PlaybackFocusEvent.duck,
              session.AndroidAudioFocus.lossTransient =>
                PlaybackFocusEvent.transientPause,
              _ => PlaybackFocusEvent.pause,
            });
          },
        ),
      );
      return granted;
    } finally {
      // audio_session 0.2.4 stores the native request even when denied.
      // Abandon it so a later request cannot be mistaken for a grant.
      if (!granted) await abandon();
    }
  }

  @override
  Future<void> abandon() async {
    try {
      if (_needsAbandon) await _manager.abandonAudioFocus();
      _needsAbandon = false;
    } finally {
      _foreground?.release();
    }
  }
}
