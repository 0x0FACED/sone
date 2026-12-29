import 'dart:async';
import 'dart:math';

import 'equalizer.dart';
import 'library.dart';
import 'playback_rate.dart';

enum PlaybackStatus { stopped, paused, playing }

enum RepeatMode { off, all, one }

final class PlaybackException implements Exception {
  const PlaybackException(this.message);

  final String message;

  @override
  String toString() => message;
}

final class PlayableTrack {
  const PlayableTrack(this.track, this.localPath);

  final Track track;
  final Future<String> Function() localPath;
}

final class PlaybackSnapshot {
  const PlaybackSnapshot._({
    this.track,
    this.status = PlaybackStatus.stopped,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.volume = 1,
    this.playbackRate = 1,
    this.upcoming = const [],
    this.shuffle = false,
    this.repeat = RepeatMode.off,
    this.isLoading = false,
    this.canNext = false,
    this.canPrevious = false,
    this.canSeek = false,
    this.stopAfterCurrentTrack = false,
    this.error,
  });

  final Track? track;
  final PlaybackStatus status;
  final Duration position;
  final Duration duration;
  final double volume;
  final double playbackRate;
  final List<Track> upcoming;
  final bool shuffle;
  final RepeatMode repeat;
  final bool isLoading;
  final bool canNext;
  final bool canPrevious;
  final bool canSeek;
  final bool stopAfterCurrentTrack;
  final PlaybackException? error;

  bool get canPlay => track != null;
  bool get canPause => track != null;
}

sealed class AudioEvent {
  const AudioEvent(this.session);

  final int session;
}

final class AudioProgress extends AudioEvent {
  const AudioProgress(
    super.session,
    this.position,
    this.duration,
    this.canSeek,
  );

  final Duration position;
  final Duration duration;
  final bool canSeek;
}

final class AudioEnded extends AudioEvent {
  const AudioEnded(super.session);
}

final class AudioFailed extends AudioEvent {
  const AudioFailed(super.session);
}

/// Emitted by [CrossfadeAudioEngine] when the outgoing track finishes fading
/// and the incoming track [nextSession] becomes the active playback track.
final class AudioCrossfadeCompleted extends AudioEvent {
  const AudioCrossfadeCompleted(super.session, this.nextSession, this.progress);

  final int nextSession;
  final AudioProgress progress;
}

abstract interface class AudioEngine {
  Stream<AudioEvent> get events;

  /// Opens one local file and confirms it is ready without starting audio.
  Future<AudioProgress?> open(String localPath, int session);
  Future<void> play();
  Future<void> pause();
  Future<void> stop();

  /// Returns the committed position. Open and seek return null on cancellation.
  Future<Duration?> seek(Duration position);
  Future<void> setVolume(double volume);
  Future<void> dispose();

  /// Invalidates old media events and confirmation waits without issuing an
  /// engine command. In-flight commands are still drained before the next one.
  void cancelPending();
}

/// Optional audio engine capability for overlapping equal-power crossfades.
abstract interface class CrossfadeAudioEngine implements AudioEngine {
  /// Pre-opens [localPath] quietly in a secondary slot without interrupting
  /// active playback. Returns false if unavailable, superseded, or canceled.
  Future<bool> prepareNext(String localPath);

  /// Stops any unused pre-opened secondary track.
  Future<void> cancelPrepared();

  /// Starts fading out the currently playing track while fading in
  /// [localPath] for [nextSession] over [duration]. Keeps the current track
  /// active until it finishes, then emits [AudioCrossfadeCompleted].
  /// Returns false if canceled before the overlap starts.
  Future<bool> startCrossfade(
    String localPath,
    int nextSession,
    Duration duration,
  );

  /// Stops any incoming crossfade or prepared track, snapping active gain to 1.
  Future<void> cancelCrossfade();
}

/// Optional audio engine capability for live equalizer filtering.
abstract interface class EqualizerAudioEngine implements AudioEngine {
  Future<void> setEqualizer(EqualizerPrefs prefs);
}

/// Optional audio engine capability for changing playback speed.
abstract interface class PlaybackRateAudioEngine implements AudioEngine {
  Future<void> setRate(double rate);
}

/// Changes to platform audio focus.
enum PlaybackFocusEvent {
  /// Hard focus loss (or output route loss): pause and release focus.
  pause,

  /// Short interruption (call, navigation, transient focus request): pause,
  /// keep the focus request, and resume on [restore].
  transientPause,

  /// Another app is playing a short duckable sound (e.g. a notification):
  /// lower playback volume without changing the user's volume setting.
  duck,

  /// Audio focus is available again: restore ducked volume and resume after
  /// a [transientPause].
  restore,
}

abstract interface class PlaybackFocus {
  double get duckVolumeFactor;
  Stream<PlaybackFocusEvent> get interruptions;
  Future<bool> request(bool Function() canStart);
  Future<void> abandon();
}

final class PlaybackController {
  /// By default completion stops unless an explicit repeat mode is selected.
  PlaybackController(
    this._engine, {
    bool advanceOnEnd = false,
    PlaybackFocus? focus,
  }) : _advanceOnEnd = advanceOnEnd,
       _focus = focus,
       _duckVolumeFactor = focus?.duckVolumeFactor {
    _events = _engine.events.listen(_onAudioEvent);
    _interruptions = focus?.interruptions.listen(_onFocusEvent);
  }

  final AudioEngine _engine;
  final bool _advanceOnEnd;
  final PlaybackFocus? _focus;
  Random? _random;
  late final StreamSubscription<AudioEvent> _events;
  late final StreamSubscription<void>? _interruptions;
  final _changes = StreamController<PlaybackSnapshot>.broadcast();
  final _seeked = StreamController<Duration>.broadcast(sync: true);

  PlaybackSnapshot _state = const PlaybackSnapshot._();
  PlaybackSnapshot get state => _state;
  Stream<PlaybackSnapshot> get changes => _changes.stream;
  Stream<Duration> get seeked => _seeked.stream;

  List<PlayableTrack> _queue = [];
  List<PlayableTrack>? _unshuffledQueue;
  int _index = -1;
  int _sessionCounter = 0;
  int _session = 0;
  int _queueVersion = 0;
  bool _opened = false;
  bool _disposed = false;
  bool _hasFocus = false;
  bool _ducked = false;
  double? _duckVolumeFactor;
  bool _resumeAfterFocusGain = false;
  int _pauseGeneration = 0;
  PlaybackStatus _intent = PlaybackStatus.stopped;
  Duration _crossfadeDuration = Duration.zero;
  EqualizerPrefs _equalizer = EqualizerPrefs();
  _CrossfadePrep? _crossfadePrep;
  _CrossfadeTarget? _crossfadeTarget;
  int? _crossfadeBlockedSession;
  bool _crossfadeInFlight = false;
  Future<void> _tail = Future<void>.value();
  Future<void>? _loading;
  Future<void>? _disposal;

  static const _maxCrossfade = Duration(seconds: 6);
  static const _prepareLead = Duration(seconds: 4);
  static const _minCrossfadeRemaining = Duration(milliseconds: 250);

  double _effectiveVolume(double volume) =>
      _ducked ? volume * _duckVolumeFactor! : volume;

  /// The percentage of the user's volume kept while ducked, if supported.
  int? get duckingVolumePercent {
    final factor = _duckVolumeFactor;
    return factor == null ? null : (factor * 100).round();
  }

  Future<void> setDuckingVolumePercent(int percent) async {
    final factor = percent.clamp(0, 100) / 100;
    if (_disposed || _duckVolumeFactor == null || _duckVolumeFactor == factor) {
      return;
    }
    _duckVolumeFactor = factor;
    if (!_ducked) return;
    await _serialize(() async {
      if (_disposed || !_ducked || _duckVolumeFactor != factor) return;
      await _applyFocusVolume();
    });
  }

  void _onFocusEvent(PlaybackFocusEvent event) {
    switch (event) {
      case PlaybackFocusEvent.pause:
        _resumeAfterFocusGain = false;
        unawaited(_pauseFromFocus(releaseFocus: true, resumeOnGain: false));
      case PlaybackFocusEvent.transientPause:
        unawaited(_pauseFromFocus(releaseFocus: false, resumeOnGain: true));
      case PlaybackFocusEvent.duck:
        unawaited(_setDucked(true));
      case PlaybackFocusEvent.restore:
        unawaited(_handleFocusRestore());
    }
  }

  Future<void> _pauseFromFocus({
    required bool releaseFocus,
    required bool resumeOnGain,
  }) async {
    if (_disposed) return;
    _resumeAfterFocusGain = resumeOnGain;
    if (_intent != PlaybackStatus.playing) {
      if (releaseFocus && _hasFocus) {
        await _serialize(_releaseFocus);
      }
      return;
    }
    _intent = PlaybackStatus.paused;
    _pauseGeneration++;
    final session = _session;
    await _serialize(() async {
      try {
        if (_isCurrent(session) &&
            _opened &&
            state.status == PlaybackStatus.playing) {
          await _engine.pause();
          if (_isCurrent(session)) {
            _publish(status: PlaybackStatus.paused);
          }
        }
      } catch (_) {
        if (!_isCurrent(session)) return;
        _finish(
          error: const PlaybackException('Could not control audio playback.'),
        );
      } finally {
        if (releaseFocus) await _releaseFocus();
      }
    });
  }

  Future<void> _setDucked(bool ducked) async {
    if (_disposed || _ducked == ducked) return;
    _ducked = ducked;
    await _serialize(() async {
      if (_disposed || _ducked != ducked) return;
      await _applyFocusVolume();
    });
  }

  Future<void> _applyFocusVolume() async {
    try {
      await _engine.setVolume(_effectiveVolume(state.volume));
    } catch (_) {
      // Focus volume changes are best-effort; retain playback state.
    }
  }

  Future<void> _handleFocusRestore() async {
    if (_disposed) return;
    if (_ducked) await _setDucked(false);
    if (_disposed) return;
    final shouldResume = _resumeAfterFocusGain;
    _resumeAfterFocusGain = false;
    if (shouldResume &&
        _intent == PlaybackStatus.paused &&
        _index != -1 &&
        _hasFocus) {
      await play();
    }
  }

  Duration get crossfadeDuration => _crossfadeDuration;
  bool get stopAfterCurrentTrack => _state.stopAfterCurrentTrack;

  void setStopAfterCurrentTrack(bool enabled) {
    if (_disposed || enabled == _state.stopAfterCurrentTrack) return;
    if (enabled) {
      _cancelCrossfadePrep(cancelActiveFade: true);
    }
    _publish(stopAfterCurrentTrack: enabled);
  }

  void setCrossfade(Duration duration) {
    if (_disposed) return;
    final clamped = duration < Duration.zero
        ? Duration.zero
        : duration > _maxCrossfade
        ? _maxCrossfade
        : duration;
    if (clamped == _crossfadeDuration) return;
    _crossfadeDuration = clamped;
    _cancelCrossfadePrep(cancelActiveFade: clamped == Duration.zero);
  }

  EqualizerPrefs get equalizer => _equalizer;

  void setEqualizer(EqualizerPrefs prefs) {
    if (_disposed || prefs == _equalizer) return;
    _equalizer = prefs;
    final engine = _engine;
    if (engine is EqualizerAudioEngine) {
      unawaited(engine.setEqualizer(prefs));
    }
  }

  Future<void> setQueue(
    Iterable<PlayableTrack> tracks, {
    int index = 0,
    bool play = true,
  }) async {
    if (_disposed) return;
    final queue = List<PlayableTrack>.of(tracks);
    if (queue.isNotEmpty) RangeError.checkValidIndex(index, queue);
    _queue = queue;
    if (state.shuffle && queue.isNotEmpty) {
      _unshuffledQueue = List.of(queue);
      index = _shuffleAround(index);
    } else {
      _unshuffledQueue = null;
    }
    await _select(
      queue.isEmpty ? -1 : index,
      play ? PlaybackStatus.playing : PlaybackStatus.paused,
      queueChanged: true,
      clearStopAfterCurrentTrack: true,
    );
  }

  /// Captures the actual play order, including entries before the selection.
  ({List<Track> tracks, int index, Duration position}) snapshotQueue() => (
    tracks: [for (final entry in _queue) entry.track],
    index: _index,
    position: state.position,
  );

  /// Restores the supplied order without reshuffling or playing audio.
  Future<void> restoreQueue(
    List<PlayableTrack> queue, {
    required int index,
    required Duration position,
  }) async {
    if (_disposed) return;
    RangeError.checkValidIndex(index, queue);
    _queue = List.of(queue);
    _unshuffledQueue = null;
    final restoring = _select(
      index,
      PlaybackStatus.paused,
      queueChanged: true,
      clearStopAfterCurrentTrack: true,
    );
    final session = _session;
    await restoring;
    if (_isCurrent(session) &&
        state.status == PlaybackStatus.paused &&
        position > Duration.zero) {
      await seek(position);
    }
  }

  /// Adds to the actual playback order. An empty queue selects the entry
  /// without fetching media until playback is requested.
  Future<void> addToQueue(PlayableTrack entry, {bool playNext = false}) async {
    if (_disposed) return;
    final track = entry.track;
    if (_sameTrack(state.track, track)) return;
    final start = _index + 1;
    final queued = _queue.indexWhere(
      (existing) => _sameTrack(existing.track, track),
      start,
    );
    if (queued >= 0) {
      if (playNext) {
        moveUpcoming(queued - start, 0);
      }
      return;
    }
    _queue.insert(playNext ? start : _queue.length, entry);
    if (_unshuffledQueue case final original?) {
      final alreadyOriginal = original.any(
        (existing) => _sameTrack(existing.track, track),
      );
      if (!alreadyOriginal) {
        if (playNext && _index >= 0 && _index < _queue.length) {
          final current = _queue[_index];
          final originalIndex = original.indexWhere(
            (existing) => identical(existing, current),
          );
          if (originalIndex >= 0) {
            original.insert(originalIndex + 1, entry);
          } else {
            original.add(entry);
          }
        } else {
          original.add(entry);
        }
      }
    }
    _queueVersion++;
    _cancelCrossfadePrep();
    if (_index < 0) {
      await _select(0, PlaybackStatus.stopped);
    } else {
      _publish(upcoming: _upcoming());
    }
  }

  void moveUpcoming(int from, int to) {
    if (_disposed || from == to || !_isUpcoming(from) || !_isUpcoming(to)) {
      return;
    }
    final start = _index + 1;
    _queue.insert(start + to, _queue.removeAt(start + from));
    _queueVersion++;
    _cancelCrossfadePrep();
    _publish(upcoming: _upcoming());
  }

  void removeUpcoming(int index) {
    if (_disposed || !_isUpcoming(index)) return;
    final removed = _queue.removeAt(_index + 1 + index);
    _unshuffledQueue?.removeWhere((entry) => identical(entry, removed));
    _queueVersion++;
    _cancelCrossfadePrep();
    _publish(upcoming: _upcoming());
  }

  /// Drops tracks from a disconnected source, including playback history.
  Future<void> removeTracksWhere(bool Function(Track) remove) async {
    if (_disposed) return;
    final oldLength = _queue.length;
    var count = 0;
    var selected = -1;
    for (var i = 0; i < oldLength; i++) {
      final entry = _queue[i];
      if (remove(entry.track)) continue;
      if (i == _index) selected = count;
      if (i != count) _queue[count] = entry;
      count++;
    }
    if (count == oldLength) return;
    _queue.length = count;
    _unshuffledQueue?.removeWhere((entry) => remove(entry.track));
    if (count == 0) _unshuffledQueue = null;
    _queueVersion++;
    _cancelCrossfadePrep();
    if (selected != -1) {
      _index = selected;
      _publish(upcoming: _upcoming());
    } else {
      await _select(
        count == 0 ? -1 : 0,
        PlaybackStatus.stopped,
        queueChanged: true,
        clearStopAfterCurrentTrack: true,
      );
    }
  }

  Future<void> playUpcoming(int index) async {
    if (_isUpcoming(index)) {
      await _select(
        _index + 1 + index,
        PlaybackStatus.playing,
        clearStopAfterCurrentTrack: true,
      );
    }
  }

  /// Replaces metadata without interrupting playback or changing order.
  void refreshTrackMetadata(Track updated) =>
      _refreshMetadata(updated: updated);

  void refreshQueueMetadata(Map<Object, Track> updates) {
    if (updates.isNotEmpty) _refreshMetadata(updates: updates);
  }

  void _refreshMetadata({Track? updated, Map<Object, Track>? updates}) {
    if (_disposed) return;
    final identity = updated?.identity;
    var changed = false;
    Track? current;
    for (var i = 0; i < _queue.length; i++) {
      final entry = _queue[i];
      final key = entry.track.identity;
      final next = updates?[key] ?? (key == identity ? updated : null);
      if (next == null || identical(entry.track, next)) continue;
      _queue[i] = PlayableTrack(next, entry.localPath);
      if (i == _index) current = next;
      changed = true;
    }
    if (_unshuffledQueue case final original?) {
      for (var i = 0; i < original.length; i++) {
        final entry = original[i];
        final key = entry.track.identity;
        final next = updates?[key] ?? (key == identity ? updated : null);
        if (next == null || identical(entry.track, next)) continue;
        original[i] = PlayableTrack(next, entry.localPath);
      }
    }
    if (changed) {
      _publish(
        replaceTrack: current != null,
        track: current,
        upcoming: _upcoming(),
      );
    }
  }

  /// Shuffles all other tracks after the current track while keeping it
  /// playing, and restores the original order when shuffle is turned off.
  void setShuffle(bool shuffle) {
    if (_disposed || shuffle == state.shuffle) return;
    var upcomingChanged = false;
    if (shuffle) {
      if (_queue.isNotEmpty && _index >= 0) {
        _unshuffledQueue = List.of(_queue);
        _index = _shuffleAround(_index);
        upcomingChanged = true;
      }
    } else {
      final original = _unshuffledQueue;
      _unshuffledQueue = null;
      if (original != null && _index >= 0 && _index < _queue.length) {
        final current = _queue[_index];
        var restoredIndex = original.indexWhere(
          (entry) => identical(entry, current),
        );
        if (restoredIndex < 0) {
          restoredIndex = original.indexWhere(
            (entry) => _sameTrack(entry.track, current.track),
          );
        }
        if (restoredIndex >= 0) {
          _queue = original;
          _index = restoredIndex;
          upcomingChanged = true;
        }
      }
    }
    _queueVersion++;
    _cancelCrossfadePrep();
    _publish(shuffle: shuffle, upcoming: upcomingChanged ? _upcoming() : null);
  }

  void setRepeat(RepeatMode repeat) {
    if (_disposed || repeat == state.repeat) return;
    _queueVersion++;
    _cancelCrossfadePrep();
    _publish(repeat: repeat);
  }

  bool _isUpcoming(int index) => index >= 0 && index < state.upcoming.length;

  List<Track> _upcoming() => _index + 1 == _queue.length
      ? const []
      : List.unmodifiable(_queue.skip(_index + 1).map((entry) => entry.track));

  static bool _sameTrack(Track? first, Track second) =>
      first?.chatId == second.chatId && first?.messageId == second.messageId;

  int _shuffleAround(int index) {
    final current = _queue[index];
    final others = [
      for (var i = 0; i < _queue.length; i++)
        if (i != index) _queue[i],
    ];
    if (others.length > 1) {
      final random = _random ??= Random();
      for (var i = others.length - 1; i > 0; i--) {
        final j = random.nextInt(i + 1);
        final swap = others[i];
        others[i] = others[j];
        others[j] = swap;
      }
    }
    _queue = [current, ...others];
    return 0;
  }

  Future<void> play() async {
    if (_disposed || _index == -1) return;
    _resumeAfterFocusGain = false;
    if (!_opened) {
      _intent = PlaybackStatus.playing;
      await (_loading ?? _select(_index, _intent));
      return;
    }
    _intent = PlaybackStatus.playing;
    final session = _session;
    final generation = _pauseGeneration;
    await _serialize(() async {
      if (state.status == PlaybackStatus.playing) return;
      try {
        await _start(session, generation);
      } catch (_) {
        if (!_isCurrent(session)) return;
        const error = PlaybackException('Could not control audio playback.');
        _finish(error: error);
        throw error;
      }
    });
  }

  Future<void> pause() async {
    if (_disposed) return;
    _resumeAfterFocusGain = false;
    if (_intent != PlaybackStatus.playing) {
      if (_hasFocus) await _serialize(_releaseFocus);
      return;
    }
    _intent = PlaybackStatus.paused;
    _pauseGeneration++;
    final session = _session;
    await _serialize(() async {
      try {
        if (_isCurrent(session) &&
            _opened &&
            state.status == PlaybackStatus.playing) {
          await _engine.pause();
          if (_isCurrent(session)) _publish(status: PlaybackStatus.paused);
        }
      } catch (_) {
        if (!_isCurrent(session)) return;
        const error = PlaybackException('Could not control audio playback.');
        _finish(error: error);
        throw error;
      } finally {
        await _releaseFocus();
      }
    });
  }

  Future<void> toggle() => _intent == PlaybackStatus.playing ? pause() : play();

  Future<void> stop() =>
      _select(_index, PlaybackStatus.stopped, clearStopAfterCurrentTrack: true);

  Future<void> next() async {
    if (state.canNext) {
      await _select(_nextIndex, _intent, clearStopAfterCurrentTrack: true);
    }
  }

  Future<void> previous({bool restartCurrent = false}) async {
    if (restartCurrent &&
        state.canSeek &&
        (!state.canPrevious || state.position > const Duration(seconds: 3))) {
      await seek(Duration.zero);
      return;
    }
    if (state.canPrevious) {
      await _select(_index - 1, _intent, clearStopAfterCurrentTrack: true);
    }
  }

  int get _nextIndex => _index + 1 < _queue.length ? _index + 1 : 0;

  Future<void> seek(Duration position) => _seek(position, relative: false);

  Future<void> seekBy(Duration offset) => _seek(offset, relative: true);

  Future<void> setVolume(double volume) async {
    if (_disposed) return;
    if (volume.isNaN) throw const PlaybackException('Invalid playback volume.');
    final value = volume.clamp(0.0, 1.0).toDouble();
    await _serialize(() async {
      if (_disposed || value == state.volume) return;
      try {
        await _engine.setVolume(_effectiveVolume(value));
      } catch (_) {
        if (!_disposed) {
          throw const PlaybackException('Could not change playback volume.');
        }
      }
      if (!_disposed) _publish(volume: value);
    });
  }

  Future<void> setPlaybackRate(double rate) async {
    if (_disposed) return;
    if (!rate.isFinite) {
      throw const PlaybackException('Invalid playback speed.');
    }
    final value = normalizePlaybackRate(rate);
    await _serialize(() async {
      if (_disposed || value == state.playbackRate) return;
      final engine = _engine;
      if (engine is PlaybackRateAudioEngine) {
        try {
          await engine.setRate(value);
        } catch (_) {
          if (!_disposed) {
            throw const PlaybackException('Could not change playback speed.');
          }
        }
      }
      if (!_disposed) _publish(playbackRate: value);
    });
  }

  Future<void> dispose() {
    if (_disposal case final existing?) return existing;
    _disposed = true;
    _invalidate();
    return _disposal = _dispose();
  }

  Future<void> _dispose() async {
    try {
      await _interruptions?.cancel();
      await _events.cancel();
      await _serialize(() async {
        try {
          await _engine.dispose();
        } finally {
          await _releaseFocus();
        }
      });
    } catch (_) {
      throw const PlaybackException('Could not close the audio player.');
    } finally {
      // Closing a stream may wait for a paused listener; disposal must not.
      unawaited(_changes.close());
      unawaited(_seeked.close());
    }
  }

  bool _isCurrent(int session) => !_disposed && session == _session;

  int _invalidate() {
    final next = _session = ++_sessionCounter;
    _opened = false;
    _loading = null;
    _queueVersion++;
    _crossfadePrep = null;
    _crossfadeTarget = null;
    _crossfadeBlockedSession = null;
    _crossfadeInFlight = false;
    _engine.cancelPending();
    return next;
  }

  Future<void> _select(
    int index,
    PlaybackStatus intent, {
    bool queueChanged = false,
    bool clearStopAfterCurrentTrack = false,
  }) {
    if (_disposed) return Future<void>.value();
    _resumeAfterFocusGain = false;
    final session = _invalidate();
    queueChanged = queueChanged || index != _index;
    _index = index;
    final selected = index == -1 ? null : _queue[index];
    final track = selected?.track;
    _intent = selected == null ? PlaybackStatus.stopped : intent;
    final loading = _intent != PlaybackStatus.stopped;
    _publish(
      replaceTrack: true,
      track: track,
      status: PlaybackStatus.stopped,
      position: Duration.zero,
      duration: identical(track, state.track) ? state.duration : Duration.zero,
      upcoming: queueChanged ? _upcoming() : null,
      isLoading: loading,
      canSeek: false,
      stopAfterCurrentTrack: clearStopAfterCurrentTrack ? false : null,
    );

    final stopped = _serialize(() async {
      try {
        if (!_isCurrent(session)) return;
        await _engine.stop();
      } catch (_) {
        if (!_isCurrent(session)) return;
        const error = PlaybackException('Could not stop audio playback.');
        _finish(error: error, unload: false);
        throw error;
      } finally {
        // Keep focus through an uninterrupted track change. Route loss or
        // interruption can still cancel playback while the new file loads.
        if (intent != PlaybackStatus.playing ||
            _intent != PlaybackStatus.playing) {
          await _releaseFocus();
        }
      }
    });
    if (!loading || selected == null) return stopped;
    return _loading = _load(stopped, selected, session);
  }

  Future<void> _load(
    Future<void> stopped,
    PlayableTrack selected,
    int session,
  ) async {
    try {
      await stopped;
      if (!_isCurrent(session)) return;
      final String path;
      try {
        path = await selected.localPath();
      } catch (failure) {
        if (!_isCurrent(session)) return;
        final error = failure is PlaybackException
            ? failure
            : const PlaybackException('Could not get the selected audio file.');
        _finish(error: error, unload: false);
        throw error;
      }
      if (!_isCurrent(session)) return;
      await _serialize(() async {
        if (!_isCurrent(session)) return;
        try {
          final progress = await _engine.open(path, session);
          if (!_isCurrent(session) || progress == null) return;
          _opened = true;
          final shouldPlay = _intent == PlaybackStatus.playing;
          _publish(
            status: PlaybackStatus.paused,
            position: progress.position,
            duration: progress.duration > Duration.zero
                ? progress.duration
                : state.duration,
            canSeek: progress.canSeek,
            isLoading: shouldPlay,
          );
          if (shouldPlay) await _start(session, _pauseGeneration);
        } catch (failure) {
          if (!_isCurrent(session)) return;
          final error = failure is PlaybackException
              ? failure
              : const PlaybackException(
                  'Could not open the selected audio file.',
                );
          _finish(error: error);
          throw error;
        }
      });
    } finally {
      if (_isCurrent(session)) {
        _loading = null;
        _publish(isLoading: false);
      }
    }
  }

  bool _canStart(int session, int generation) =>
      _isCurrent(session) &&
      _intent == PlaybackStatus.playing &&
      _pauseGeneration == generation;

  Future<void> _start(int session, int generation) async {
    if (!_canStart(session, generation)) return;
    final focus = _focus;
    if (focus != null && !_hasFocus) {
      try {
        _hasFocus = await focus.request(() => _canStart(session, generation));
      } catch (_) {
        // A platform failure is not permission to start audio.
        _hasFocus = false;
      }
      if (!_canStart(session, generation)) {
        await _releaseFocus();
        return;
      }
      if (!_hasFocus) {
        _intent = PlaybackStatus.paused;
        _publish(
          isLoading: false,
          error: const PlaybackException('Could not get audio focus.'),
        );
        return;
      }
    }

    await _engine.play();
    if (_canStart(session, generation)) {
      _publish(
        status: PlaybackStatus.playing,
        isLoading: false,
        clearError: true,
      );
    } else if (_isCurrent(session)) {
      // The play command was already dispatched when pause arrived.
      await _engine.pause();
    }
  }

  Future<void> _releaseFocus() async {
    if (_ducked) {
      _ducked = false;
      await _applyFocusVolume();
    }
    if (!_hasFocus) return;
    _hasFocus = false;
    try {
      await _focus!.abandon();
    } catch (_) {
      if (!_disposed) {
        _publish(
          error: const PlaybackException('Could not release audio focus.'),
        );
      }
    }
  }

  Future<void> _seek(Duration offset, {required bool relative}) async {
    if (_disposed || !state.canSeek) return;
    final session = _session;
    await _serialize(() async {
      if (!_isCurrent(session) || !state.canSeek) return;
      final target = relative
          ? _relativeTarget(offset, state.position, state.duration)
          : _bound(offset, state.duration);
      if (target == state.position) return;
      final Duration? actual;
      try {
        actual = await _engine.seek(target);
      } catch (_) {
        if (!_isCurrent(session)) return;
        throw const PlaybackException(
          'Could not seek in the selected audio file.',
        );
      }
      if (!_isCurrent(session) || actual == null) return;
      _crossfadeTarget = null;
      _publish(position: actual);
      _seeked.add(state.position);
      if (_crossfadePrep case final prep? when prep.session == session) {
        final total = state.duration;
        if (total <= Duration.zero ||
            total - actual > _crossfadeDuration + _prepareLead) {
          _crossfadePrep = null;
          if (_engine case final CrossfadeAudioEngine crossfade
              when prep.enginePrepared) {
            await crossfade.cancelPrepared();
          }
        }
      }
      _maybeCrossfade(session, actual, state.duration);
    });
  }

  Future<void> _serialize(Future<void> Function() command) {
    final result = _tail.then((_) => command());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  bool get _canAutoAdvance =>
      !_state.stopAfterCurrentTrack &&
      (_advanceOnEnd || state.repeat == RepeatMode.all) &&
      state.canNext &&
      state.repeat != RepeatMode.one;

  void _cancelCrossfadePrep({bool cancelActiveFade = false}) {
    final prep = _crossfadePrep;
    final hadTarget = _crossfadeTarget != null;
    final wasPrepared = prep?.enginePrepared ?? false;
    _crossfadePrep = null;
    _crossfadeTarget = null;
    _crossfadeBlockedSession = null;
    if (!cancelActiveFade && !hadTarget && !wasPrepared) return;
    final engine = _engine;
    if (engine is! CrossfadeAudioEngine) return;
    if (cancelActiveFade || hadTarget) {
      unawaited(_serialize(engine.cancelCrossfade));
    } else {
      unawaited(
        _serialize(() async {
          if (_crossfadePrep == null && _crossfadeTarget == null) {
            await engine.cancelPrepared();
          }
        }),
      );
    }
  }

  void _maybeCrossfade(
    int session,
    Duration position,
    Duration effectiveDuration,
  ) {
    final engine = _engine;
    if (engine is! CrossfadeAudioEngine) return;
    if (_crossfadeDuration <= Duration.zero) return;
    if (_crossfadeInFlight ||
        _crossfadeTarget != null ||
        _crossfadeBlockedSession == session) {
      return;
    }
    if (_intent != PlaybackStatus.playing ||
        state.status != PlaybackStatus.playing) {
      return;
    }
    if (!_canAutoAdvance) return;

    final total = effectiveDuration > Duration.zero
        ? effectiveDuration
        : state.duration;
    if (total < _crossfadeDuration * 2 + const Duration(seconds: 2)) return;

    final remaining = total - position;
    if (remaining <= Duration.zero) return;

    if (remaining <= _crossfadeDuration + _prepareLead) {
      final prep = _crossfadePrep;
      if (prep == null ||
          prep.session != session ||
          prep.queueVersion != _queueVersion) {
        unawaited(_prepareCrossfade(session));
        return;
      }
      if (remaining <= _crossfadeDuration &&
          remaining > _minCrossfadeRemaining &&
          prep.path != null &&
          !prep.failed) {
        unawaited(_triggerCrossfade(session, prep));
      }
    }
  }

  Future<void> _prepareCrossfade(int session) async {
    final engine = _engine;
    if (engine is! CrossfadeAudioEngine) return;
    if (!_isCurrent(session) ||
        _crossfadeDuration <= Duration.zero ||
        !_canAutoAdvance) {
      return;
    }
    final targetIndex = _nextIndex;
    final target = _queue[targetIndex];
    final queueVersion = _queueVersion;
    final prep = _CrossfadePrep(
      session: session,
      targetIndex: targetIndex,
      target: target,
      queueVersion: queueVersion,
    );
    _crossfadePrep = prep;

    final String path;
    try {
      path = await target.localPath();
    } catch (_) {
      if (identical(_crossfadePrep, prep)) prep.failed = true;
      return;
    }
    if (!identical(_crossfadePrep, prep) ||
        !_isCurrent(session) ||
        _queueVersion != queueVersion ||
        _crossfadeDuration <= Duration.zero ||
        !_canAutoAdvance) {
      return;
    }
    prep.path = path;

    final remainingNow = state.duration - state.position;
    if (_intent == PlaybackStatus.playing &&
        state.status == PlaybackStatus.playing &&
        remainingNow <= _crossfadeDuration &&
        remainingNow > _minCrossfadeRemaining) {
      unawaited(_triggerCrossfade(session, prep));
      return;
    }

    await _serialize(() async {
      if (!identical(_crossfadePrep, prep) ||
          !_isCurrent(session) ||
          _queueVersion != queueVersion ||
          _crossfadeDuration <= Duration.zero ||
          _intent != PlaybackStatus.playing ||
          state.status != PlaybackStatus.playing) {
        return;
      }
      try {
        final ready = await engine.prepareNext(path);
        if (!identical(_crossfadePrep, prep) ||
            !_isCurrent(session) ||
            _queueVersion != queueVersion) {
          if (ready) await engine.cancelPrepared();
          return;
        }
        prep.enginePrepared = ready;
        final currentRemaining = state.duration - state.position;
        if (ready &&
            currentRemaining <= _crossfadeDuration &&
            currentRemaining > _minCrossfadeRemaining) {
          unawaited(_triggerCrossfade(session, prep));
        }
      } catch (_) {
        if (identical(_crossfadePrep, prep)) prep.failed = true;
      }
    });
  }

  Future<void> _triggerCrossfade(int session, _CrossfadePrep prep) async {
    final engine = _engine;
    if (engine is! CrossfadeAudioEngine) return;
    if (_crossfadeInFlight ||
        !identical(_crossfadePrep, prep) ||
        !_isCurrent(session) ||
        _queueVersion != prep.queueVersion ||
        prep.path == null ||
        prep.failed) {
      return;
    }
    _crossfadeInFlight = true;
    final generation = _pauseGeneration;
    try {
      await _serialize(() async {
        if (!identical(_crossfadePrep, prep) ||
            !_isCurrent(session) ||
            _queueVersion != prep.queueVersion ||
            !_canStart(session, generation) ||
            _crossfadeDuration <= Duration.zero ||
            !_canAutoAdvance) {
          return;
        }
        final total = state.duration;
        final remaining = total - state.position;
        if (total < _crossfadeDuration * 2 + const Duration(seconds: 2) ||
            remaining <= _minCrossfadeRemaining) {
          return;
        }
        final fadeDuration = remaining < _crossfadeDuration
            ? remaining
            : _crossfadeDuration;
        final nextSession = ++_sessionCounter;
        final bool started;
        try {
          started = await engine.startCrossfade(
            prep.path!,
            nextSession,
            fadeDuration,
          );
        } catch (_) {
          if (_isCurrent(session)) {
            _crossfadeBlockedSession = session;
            _crossfadePrep = null;
          }
          return;
        }
        if (!started || !_isCurrent(session)) return;
        if (!_canStart(session, generation)) {
          await engine.cancelCrossfade();
          return;
        }

        _crossfadePrep = null;
        _crossfadeBlockedSession = null;
        _crossfadeTarget = _CrossfadeTarget(
          session: session,
          nextSession: nextSession,
          index: prep.targetIndex,
          target: prep.target,
        );
      });
    } finally {
      _crossfadeInFlight = false;
    }
  }

  void _onAudioEvent(AudioEvent event) {
    if (!_isCurrent(event.session) || !_opened) return;
    switch (event) {
      case AudioProgress(:final position, :final duration, :final canSeek):
        _publish(
          position: position,
          duration: duration > Duration.zero ? duration : state.duration,
          canSeek: canSeek,
        );
        _maybeCrossfade(event.session, position, duration);
      case AudioCrossfadeCompleted(:final nextSession, :final progress):
        final target = _crossfadeTarget;
        if (target == null ||
            target.session != event.session ||
            target.nextSession != nextSession) {
          return;
        }
        _session = nextSession;
        _index = target.index;
        _opened = true;
        _queueVersion++;
        _crossfadePrep = null;
        _crossfadeTarget = null;
        _crossfadeBlockedSession = null;

        final nextTrack = target.target.track;
        final nextDuration = progress.duration > Duration.zero
            ? progress.duration
            : nextTrack.duration;
        _publish(
          replaceTrack: true,
          track: nextTrack,
          status: _intent == PlaybackStatus.playing
              ? PlaybackStatus.playing
              : PlaybackStatus.paused,
          position: progress.position,
          duration: nextDuration,
          upcoming: _upcoming(),
          isLoading: false,
          canSeek: progress.canSeek,
          clearError: true,
        );
      case AudioEnded():
        if (_state.stopAfterCurrentTrack) {
          _finish(
            position: state.duration > Duration.zero
                ? state.duration
                : state.position,
            clearStopAfterCurrentTrack: true,
          );
          return;
        }
        if (_intent == PlaybackStatus.playing) {
          final repeat = state.repeat;
          if (repeat == RepeatMode.one) {
            _select(_index, PlaybackStatus.playing).ignore();
            return;
          }
          if ((_advanceOnEnd || repeat == RepeatMode.all) && state.canNext) {
            _select(_nextIndex, PlaybackStatus.playing).ignore();
            return;
          }
        }
        _finish(
          position: state.duration > Duration.zero
              ? state.duration
              : state.position,
        );
      case AudioFailed():
        _finish(error: const PlaybackException('Audio playback failed.'));
    }
  }

  void _finish({
    PlaybackException? error,
    Duration? position,
    bool unload = true,
    bool clearStopAfterCurrentTrack = false,
  }) {
    final session = _invalidate();
    _resumeAfterFocusGain = false;
    _intent = PlaybackStatus.stopped;
    _publish(
      status: PlaybackStatus.stopped,
      position: position ?? Duration.zero,
      isLoading: false,
      canSeek: false,
      stopAfterCurrentTrack: clearStopAfterCurrentTrack ? false : null,
      error: error,
    );
    if (!unload && !_hasFocus) return;
    unawaited(
      _serialize(() async {
        try {
          if (!_isCurrent(session)) return;
          if (unload) await _engine.stop();
        } catch (_) {
          if (_isCurrent(session)) {
            _publish(
              error: const PlaybackException('Could not stop audio playback.'),
            );
          }
        } finally {
          await _releaseFocus();
        }
      }),
    );
  }

  static Duration _bound(Duration position, Duration duration) {
    if (position < Duration.zero) return Duration.zero;
    return duration > Duration.zero && position > duration
        ? duration
        : position;
  }

  static Duration _relativeTarget(
    Duration offset,
    Duration position,
    Duration duration,
  ) {
    if (offset < -position) return Duration.zero;
    final limit = duration > Duration.zero
        ? duration
        : const Duration(microseconds: 0x7fffffffffffffff);
    if (offset > limit - position) return limit;
    return position + offset;
  }

  void _publish({
    bool replaceTrack = false,
    Track? track,
    PlaybackStatus? status,
    Duration? position,
    Duration? duration,
    double? volume,
    double? playbackRate,
    List<Track>? upcoming,
    bool? shuffle,
    RepeatMode? repeat,
    bool? isLoading,
    bool? canSeek,
    bool? stopAfterCurrentTrack,
    PlaybackException? error,
    bool clearError = false,
  }) {
    final previous = _state;
    track = replaceTrack ? track : previous.track;
    final problem = replaceTrack || clearError
        ? error
        : error ?? previous.error;
    status ??= previous.status;
    duration ??= previous.duration;
    position = _bound(position ?? previous.position, duration);
    volume ??= previous.volume;
    playbackRate ??= previous.playbackRate;
    canSeek ??= previous.canSeek;
    stopAfterCurrentTrack ??= previous.stopAfterCurrentTrack;
    upcoming ??= previous.upcoming;
    shuffle ??= previous.shuffle;
    repeat ??= previous.repeat;
    isLoading ??= previous.isLoading;
    final canNext =
        _index >= 0 && (_index + 1 < _queue.length || repeat == RepeatMode.all);
    final canPrevious = _index > 0;
    if (identical(track, previous.track) &&
        status == previous.status &&
        position == previous.position &&
        duration == previous.duration &&
        volume == previous.volume &&
        playbackRate == previous.playbackRate &&
        identical(upcoming, previous.upcoming) &&
        shuffle == previous.shuffle &&
        repeat == previous.repeat &&
        isLoading == previous.isLoading &&
        canSeek == previous.canSeek &&
        stopAfterCurrentTrack == previous.stopAfterCurrentTrack &&
        canNext == previous.canNext &&
        canPrevious == previous.canPrevious &&
        identical(problem, previous.error)) {
      return;
    }
    _changes.add(
      _state = PlaybackSnapshot._(
        track: track,
        status: status,
        position: position,
        duration: duration,
        volume: volume,
        playbackRate: playbackRate,
        upcoming: upcoming,
        shuffle: shuffle,
        repeat: repeat,
        isLoading: isLoading,
        canNext: canNext,
        canPrevious: canPrevious,
        canSeek: canSeek,
        stopAfterCurrentTrack: stopAfterCurrentTrack,
        error: problem,
      ),
    );
  }
}

final class _CrossfadePrep {
  _CrossfadePrep({
    required this.session,
    required this.targetIndex,
    required this.target,
    required this.queueVersion,
  });

  final int session;
  final int targetIndex;
  final PlayableTrack target;
  final int queueVersion;
  String? path;
  bool enginePrepared = false;
  bool failed = false;
}

final class _CrossfadeTarget {
  const _CrossfadeTarget({
    required this.session,
    required this.nextSession,
    required this.index,
    required this.target,
  });

  final int session;
  final int nextSession;
  final int index;
  final PlayableTrack target;
}
