import 'dart:async';

import 'package:audio_session/audio_session.dart' as session;

import '../playback.dart';

final class AndroidAudioFocus implements PlaybackFocus {
  final _manager = session.AndroidAudioManager();
  final _losses = StreamController<void>.broadcast(sync: true);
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
  Stream<void> get interruptions => Stream<void>.multi((events) {
    final loss = _losses.stream.listen(events.addSync);
    final noisy = _manager.becomingNoisyEventStream.listen(events.addSync);
    events.onCancel = () async {
      await loss.cancel();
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
          willPauseWhenDucked: true,
          onAudioFocusChanged: (focus) {
            if (focus != session.AndroidAudioFocus.gain) _losses.add(null);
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
