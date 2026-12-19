import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:audio_service/audio_service.dart';
import 'package:audio_service_platform_interface/audio_service_platform_interface.dart';
import 'package:audio_service_platform_interface/method_channel_audio_service.dart';
import 'package:flutter/foundation.dart' show Uint8List;

import '../library.dart';
import '../local/audio_metadata.dart';
import '../local/local_library.dart' show RemoteArtworkResolver;
import '../playback.dart';
import 'android_audio_focus.dart';

typedef MediaArtworkResolver = Future<Uint8List?> Function(Track track);

/// Bridges Android's foreground media session to Sone's PlaybackController.
final class AndroidMediaService {
  AndroidMediaService._(this._handler, this._focus);

  final _SoneAudioHandler _handler;
  final AndroidAudioFocus _focus;
  Future<void>? _closing;

  static Future<AndroidMediaService> start(
    PlaybackController playback, {
    required AndroidAudioFocus focus,
    MediaArtworkResolver? resolveArtwork,
    RemoteArtworkResolver? artworkNotifier,
  }) async {
    // AudioService captures its platform instance at initialization. Install
    // the Android transport that acknowledges our foreground promotion.
    final platform = _ForegroundAudioServicePlatform();
    AudioServicePlatform.instance = platform;
    _SoneAudioHandler? initialized;
    final starting = AudioService.init<_SoneAudioHandler>(
      builder: () => initialized = _SoneAudioHandler(
        playback,
        resolveArtwork,
        artworkNotifier,
        platform,
      ),
      config: const AudioServiceConfig(
        androidNotificationChannelId: 'dev.sone.sone.playback',
        androidNotificationChannelName: 'Sone',
        androidNotificationIcon: 'drawable/ic_stat_sone',
        androidNotificationOngoing: false,
        androidStopForegroundOnPause: true,
        androidShowNotificationBadge: false,
        artDownscaleWidth: 512,
        artDownscaleHeight: 512,
      ),
    );
    focus.bindForeground(
      promote: () async => (await starting).promoteForeground(),
      release: () => initialized?.releaseForeground(),
    );
    try {
      return AndroidMediaService._(await starting, focus);
    } catch (_) {
      focus.unbindForeground();
      rethrow;
    }
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() {
    _focus.unbindForeground();
    return _handler.shutdown();
  }
}

/// Publishes macOS Now Playing and remote commands without Android focus hooks.
final class MacOSMediaService {
  MacOSMediaService._(this._handler);

  final _SoneAudioHandler _handler;
  Future<void>? _closing;

  static Future<MacOSMediaService> start(
    PlaybackController playback, {
    MediaArtworkResolver? resolveArtwork,
    RemoteArtworkResolver? artworkNotifier,
  }) async {
    final handler = await AudioService.init<_SoneAudioHandler>(
      builder: () =>
          _SoneAudioHandler(playback, resolveArtwork, artworkNotifier, null),
      config: const AudioServiceConfig(
        artDownscaleWidth: 512,
        artDownscaleHeight: 512,
      ),
    );
    return MacOSMediaService._(handler);
  }

  Future<void> close() => _closing ??= _handler.shutdown();
}

final class _ForegroundAudioServicePlatform extends MethodChannelAudioService {
  Completer<void>? _foregroundAck;

  Future<void> promote(void Function() publish) {
    final ack = _foregroundAck = Completer<void>();
    publish();
    return ack.future;
  }

  @override
  Future<void> setState(SetStateRequest request) async {
    final ack = _foregroundAck;
    if (ack == null ||
        request.state.processingState !=
            AudioProcessingStateMessage.buffering ||
        !request.state.playing) {
      await super.setState(request);
      return;
    }
    _foregroundAck = null;
    try {
      // The pinned service replies only after startForeground completes.
      await super.setState(request);
      ack.complete();
    } catch (error, stackTrace) {
      ack.completeError(error, stackTrace);
      rethrow;
    }
  }
}

final class _SoneAudioHandler extends BaseAudioHandler with SeekHandler {
  _SoneAudioHandler(
    this._playback,
    this._resolveArtwork,
    this._artworkNotifier,
    this._platform,
  ) {
    _lastArtworkRevision = _artworkNotifier?.artworkRevision ?? 0;
    _artworkNotifier?.addListener(_onArtworkNotifierChanged);
    _changes = _playback.changes.listen((_) => _sync(_playback.state));
    _seeks = _playback.seeked.listen(
      (_) => _sync(_playback.state, force: true),
    );
    _sync(_playback.state, force: true);
  }

  final PlaybackController _playback;
  final MediaArtworkResolver? _resolveArtwork;
  final RemoteArtworkResolver? _artworkNotifier;
  final _ForegroundAudioServicePlatform? _platform;
  late final StreamSubscription<PlaybackSnapshot> _changes;
  late final StreamSubscription<Duration> _seeks;
  Track? _lastTrack;
  String _lastTitle = '';
  String _lastArtist = '';
  Duration _lastDuration = Duration.zero;
  bool? _lastPlaying;
  AudioProcessingState? _lastProcessingState;
  bool? _lastCanNext;
  bool? _lastCanPrevious;
  bool? _lastCanSeek;
  RepeatMode? _lastRepeat;
  bool? _lastShuffle;
  double? _lastPlaybackRate;
  Uri? _lastArtUri;
  File? _lastArtFile;
  int _lastArtworkRevision = 0;
  int _artGeneration = 0;
  bool _focusActive = false;
  bool _startingPlayback = false;

  Future<void> promoteForeground() {
    _focusActive = true;
    _startingPlayback = true;
    return _platform!.promote(() => _sync(_playback.state, promote: true));
  }

  void releaseForeground() {
    if (!_focusActive) return;
    _focusActive = false;
    _startingPlayback = false;
    _sync(_playback.state);
  }

  void _onArtworkNotifierChanged() {
    final notifier = _artworkNotifier;
    if (notifier == null) return;
    final nextRevision = notifier.artworkRevision;
    if (nextRevision == _lastArtworkRevision) return;
    _lastArtworkRevision = nextRevision;
    final current = _lastTrack;
    if (current == null) return;
    _lastArtUri = null;
    mediaItem.add(_toMediaItem(current, _lastDuration, null));
    unawaited(_publishArtwork(current, ++_artGeneration));
  }

  void _sync(
    PlaybackSnapshot state, {
    bool force = false,
    bool promote = false,
  }) {
    final track = state.track;

    final trackChanged = !identical(track, _lastTrack);
    final metadataChanged =
        (track?.title ?? '') != _lastTitle ||
        (track?.artist ?? '') != _lastArtist;
    if (trackChanged || metadataChanged || state.duration != _lastDuration) {
      final pathChanged =
          track?.localPath != _lastTrack?.localPath ||
          track?.identity != _lastTrack?.identity;
      _lastTrack = track;
      _lastTitle = track?.title ?? '';
      _lastArtist = track?.artist ?? '';
      _lastDuration = state.duration;
      if (trackChanged && pathChanged) {
        _lastArtUri = null;
        final generation = ++_artGeneration;
        if (track != null) {
          unawaited(_publishArtwork(track, generation));
        }
      }
      mediaItem.add(
        track == null ? null : _toMediaItem(track, state.duration, _lastArtUri),
      );
    }

    final audible = state.status == PlaybackStatus.playing;
    if (audible) _startingPlayback = false;
    if (_startingPlayback && !promote) return;

    // AudioService models intent separately from processing. During
    // promotion Android sees buffering, not playing, and time is stationary.
    final playing = audible || promote || (_focusActive && state.isLoading);
    // On macOS keep the selected item ready after Stop: idle tears down remote
    // targets in audio_service and would prevent a hardware Play from resuming.
    final processingState = promote
        ? AudioProcessingState.buffering
        : state.isLoading
        ? AudioProcessingState.loading
        : state.status == PlaybackStatus.stopped &&
              (_platform != null || track == null)
        ? AudioProcessingState.idle
        : AudioProcessingState.ready;
    final stateChanged =
        force ||
        promote ||
        trackChanged ||
        _lastPlaying != playing ||
        _lastProcessingState != processingState ||
        _lastCanNext != state.canNext ||
        _lastCanPrevious != state.canPrevious ||
        _lastCanSeek != state.canSeek ||
        _lastRepeat != state.repeat ||
        _lastShuffle != state.shuffle ||
        _lastPlaybackRate != state.playbackRate;
    if (!stateChanged) return;

    _lastPlaying = playing;
    _lastProcessingState = processingState;
    _lastCanNext = state.canNext;
    _lastCanPrevious = state.canPrevious;
    _lastCanSeek = state.canSeek;
    _lastRepeat = state.repeat;
    _lastShuffle = state.shuffle;
    _lastPlaybackRate = state.playbackRate;

    final controls = <MediaControl>[
      if (state.canPrevious || state.canSeek) MediaControl.skipToPrevious,
      if (playing) MediaControl.pause else MediaControl.play,
      if (state.canNext) MediaControl.skipToNext,
    ];
    final compactCount = controls.length < 3 ? controls.length : 3;

    playbackState.add(
      PlaybackState(
        controls: controls,
        systemActions: {
          MediaAction.play,
          MediaAction.pause,
          MediaAction.playPause,
          if (_platform == null) MediaAction.stop,
          if (state.canPrevious || state.canSeek) MediaAction.skipToPrevious,
          if (state.canNext) MediaAction.skipToNext,
          if (state.canSeek) MediaAction.seek,
          MediaAction.seekForward,
          MediaAction.seekBackward,
        },
        androidCompactActionIndices: List<int>.generate(
          compactCount,
          (index) => index,
        ),
        processingState: processingState,
        playing: playing,
        updatePosition: state.position,
        bufferedPosition: state.position,
        speed: audible ? state.playbackRate : 0.0,
        repeatMode: switch (state.repeat) {
          RepeatMode.off => AudioServiceRepeatMode.none,
          RepeatMode.one => AudioServiceRepeatMode.one,
          RepeatMode.all => AudioServiceRepeatMode.all,
        },
        shuffleMode: state.shuffle
            ? AudioServiceShuffleMode.all
            : AudioServiceShuffleMode.none,
      ),
    );
  }

  Future<void> _publishArtwork(Track track, int generation) async {
    try {
      final path = track.localPath;
      Uint8List? bytes;
      if (_resolveArtwork != null) {
        bytes = await _resolveArtwork(track);
      } else if (path != null) {
        bytes = await Isolate.run(() => readAudioArtwork(path));
      }
      if (generation != _artGeneration || !identical(_lastTrack, track)) {
        return;
      }
      if (bytes == null || bytes.isEmpty) return;
      final previous = _lastArtFile;
      final file = File(
        '${Directory.systemTemp.path}/sone_art_${track.identity.hashCode}_$generation.img',
      );
      await file.writeAsBytes(bytes, flush: true);
      if (previous != null && previous.path != file.path) {
        unawaited(
          previous.delete().catchError(
            (_) => previous,
            test: (error) => error is FileSystemException,
          ),
        );
      }
      _lastArtFile = file;
      if (generation != _artGeneration || !identical(_lastTrack, track)) {
        return;
      }
      _lastArtUri = Uri.file(file.path);
      mediaItem.add(_toMediaItem(track, _lastDuration, _lastArtUri));
    } catch (_) {
      // Missing or unreadable artwork never blocks system media state.
    }
  }

  static MediaItem _toMediaItem(Track track, Duration duration, Uri? artUri) =>
      MediaItem(
        id: track.identity.toString(),
        title: track.title.isEmpty ? 'Sone' : track.title,
        artist: track.artist,
        album: track.album,
        duration: duration > Duration.zero ? duration : track.duration,
        artUri: artUri,
      );

  @override
  Future<void> play() => _playback.play();

  @override
  Future<void> pause() => _playback.pause();

  @override
  Future<void> click([MediaButton button = MediaButton.media]) =>
      switch (button) {
        MediaButton.media => _playback.toggle(),
        MediaButton.next => skipToNext(),
        MediaButton.previous => skipToPrevious(),
      };

  @override
  Future<void> stop() => _playback.stop();

  @override
  Future<void> onTaskRemoved() async {
    final state = _playback.state;
    if (state.status != PlaybackStatus.playing && !state.isLoading) {
      await _playback.pause();
      // Leave the selected track and position intact if the app reopens.
      _stopAdvertising();
    }
  }

  void _stopAdvertising() {
    playbackState.add(
      playbackState.value.copyWith(
        processingState: AudioProcessingState.idle,
        playing: false,
        speed: 0.0,
      ),
    );
  }

  @override
  Future<void> seek(Duration position) => _playback.seek(position);

  @override
  Future<void> skipToNext() => _playback.next();

  @override
  Future<void> skipToPrevious() => _playback.previous(restartCurrent: true);

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) async {
    _playback.setShuffle(shuffleMode != AudioServiceShuffleMode.none);
  }

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) async {
    _playback.setRepeat(switch (repeatMode) {
      AudioServiceRepeatMode.none => RepeatMode.off,
      AudioServiceRepeatMode.one => RepeatMode.one,
      AudioServiceRepeatMode.all ||
      AudioServiceRepeatMode.group => RepeatMode.all,
    });
  }

  Future<void> shutdown() async {
    _artGeneration++;
    _artworkNotifier?.removeListener(_onArtworkNotifierChanged);
    final previous = _lastArtFile;
    _lastArtFile = null;
    if (previous != null) {
      unawaited(
        previous.delete().catchError(
          (_) => previous,
          test: (error) => error is FileSystemException,
        ),
      );
    }
    await _changes.cancel();
    await _seeks.cancel();
    _stopAdvertising();
  }
}
