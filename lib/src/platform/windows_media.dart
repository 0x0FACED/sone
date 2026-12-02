import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../playback.dart';

/// One Windows SMTC session; the controller remains the only playback owner.
final class WindowsMediaService {
  WindowsMediaService._(this._playback, this._channel);

  final PlaybackController _playback;
  final MethodChannel _channel;
  StreamSubscription<PlaybackSnapshot>? _changes;
  PlaybackSnapshot? _published;
  Future<void> _pending = Future<void>.value();
  Future<void>? _closing;
  bool _closed = false;

  static Future<WindowsMediaService> start(
    PlaybackController playback, {
    MethodChannel channel = const MethodChannel('dev.sone.sone/media'),
  }) async {
    final service = WindowsMediaService._(playback, channel);
    channel.setMethodCallHandler(service._handleCommand);
    try {
      await channel.invokeMethod<void>('initialize');
      service._pending = service._publish(playback.state);
      service._changes = playback.changes.listen(service._onChanged);
      await service._pending;
      return service;
    } catch (_) {
      await service.close();
      rethrow;
    }
  }

  Future<void> _handleCommand(MethodCall call) async {
    if (_closed) return;
    switch (call.method) {
      case 'play':
        await _playback.play();
      case 'pause':
        await _playback.pause();
      case 'stop':
        await _playback.stop();
      case 'next':
        await _playback.next();
      case 'previous':
        await _playback.previous(restartCurrent: true);
      default:
        throw MissingPluginException('Unknown media command ${call.method}');
    }
  }

  void _onChanged(PlaybackSnapshot state) {
    if (_closed) return;
    _pending = _pending.then((_) => _publish(state)).catchError((
      Object error,
      StackTrace stack,
    ) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stack,
          library: 'Sone Windows media controls',
        ),
      );
    });
  }

  Future<void> _publish(PlaybackSnapshot state) async {
    final before = _published;
    if (before != null &&
        before.status == state.status &&
        before.isLoading == state.isLoading &&
        identical(before.track, state.track) &&
        before.canPlay == state.canPlay &&
        before.canPause == state.canPause &&
        before.canNext == state.canNext &&
        before.canPrevious == state.canPrevious &&
        before.canSeek == state.canSeek) {
      return;
    }
    await _channel.invokeMethod<void>('updateState', {
      'status': state.status.name,
      'loading': state.isLoading,
      'hasTrack': state.track != null,
      'canPlay': state.canPlay,
      'canPause': state.canPause,
      'canNext': state.canNext,
      'canPrevious': state.canPrevious || state.canSeek,
      'title': state.track?.title ?? '',
      'artist': state.track?.artist ?? '',
      'album': state.track?.album ?? '',
    });
    _published = state;
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    _channel.setMethodCallHandler(null);
    await _changes?.cancel();
    try {
      await _pending;
    } finally {
      await _channel.invokeMethod<void>('dispose');
    }
  }
}
