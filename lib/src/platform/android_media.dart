import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart' show Uint8List;

import '../library.dart';
import '../local/audio_metadata.dart';
import '../local/local_library.dart' show RemoteArtworkResolver;
import '../playback.dart';

typedef AndroidArtworkResolver = Future<Uint8List?> Function(Track track);

/// Bridges Android's foreground media session to Sone's PlaybackController.
final class AndroidMediaService {
  AndroidMediaService._(this._handler);

  final _SoneAudioHandler _handler;
  Future<void>? _closing;

  static Future<AndroidMediaService> start(
    PlaybackController playback, {
    AndroidArtworkResolver? resolveArtwork,
    RemoteArtworkResolver? artworkNotifier,
  }) async {
    final handler = await AudioService.init(
      builder: () =>
          _SoneAudioHandler(playback, resolveArtwork, artworkNotifier),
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
    return AndroidMediaService._(handler);
  }

  Future<void> close() => _closing ??= _handler.shutdown();
}

final class _SoneAudioHandler extends BaseAudioHandler with SeekHandler {
  _SoneAudioHandler(
    this._playback,
    this._resolveArtwork,
    this._artworkNotifier,
  ) {
    _lastArtworkRevision = _artworkNotifier?.artworkRevision ?? 0;
    _artworkNotifier?.addListener(_onArtworkNotifierChanged);
    _changes = _playback.changes.listen(_sync);
    _seeks = _playback.seeked.listen(
      (_) => _sync(_playback.state, force: true),
    );
    _sync(_playback.state, force: true);
  }

  final PlaybackController _playback;
  final AndroidArtworkResolver? _resolveArtwork;
  final RemoteArtworkResolver? _artworkNotifier;
  late final StreamSubscription<PlaybackSnapshot> _changes;
  late final StreamSubscription<Duration> _seeks;
  Track? _lastTrack;
  String _lastTitle = '';
  String _lastArtist = '';
  Duration _lastDuration = Duration.zero;
  PlaybackStatus? _lastStatus;
  bool? _lastLoading;
  bool? _lastCanNext;
  bool? _lastCanPrevious;
  bool? _lastCanSeek;
  RepeatMode? _lastRepeat;
  bool? _lastShuffle;
  Uri? _lastArtUri;
  File? _lastArtFile;
  int _lastArtworkRevision = 0;
  int _artGeneration = 0;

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

  void _sync(PlaybackSnapshot state, {bool force = false}) {
    final track = state.track;
    final playing = state.status == PlaybackStatus.playing;
    final processingState = state.isLoading
        ? AudioProcessingState.loading
        : track == null
        ? AudioProcessingState.idle
        : AudioProcessingState.ready;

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

    final stateChanged =
        force ||
        trackChanged ||
        _lastStatus != state.status ||
        _lastLoading != state.isLoading ||
        _lastCanNext != state.canNext ||
        _lastCanPrevious != state.canPrevious ||
        _lastCanSeek != state.canSeek ||
        _lastRepeat != state.repeat ||
        _lastShuffle != state.shuffle;
    if (!stateChanged) return;

    _lastStatus = state.status;
    _lastLoading = state.isLoading;
    _lastCanNext = state.canNext;
    _lastCanPrevious = state.canPrevious;
    _lastCanSeek = state.canSeek;
    _lastRepeat = state.repeat;
    _lastShuffle = state.shuffle;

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
        speed: playing ? 1.0 : 0.0,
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
  Future<void> stop() async {
    await _playback.stop();
    await super.stop();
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
    await super.stop();
  }
}
