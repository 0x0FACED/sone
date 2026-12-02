import 'dart:async';
import 'dart:io';

import 'package:media_kit/media_kit.dart';

import '../playback.dart';

final class MediaKitAudioEngine implements AudioEngine {
  MediaKitAudioEngine({bool deferInitialization = false}) {
    if (!deferInitialization) _ensurePlayer();
  }

  void _ensurePlayer() {
    if (_native != null) return;
    final player = _native = _createPlayer();
    _subscriptions = [
      player.stream.error.listen((_) => _onError()),
      player.stream.position.listen((_) => _publishProgress()),
      player.stream.duration.listen((_) => _publishProgress()),
      player.stream.completed.listen((completed) {
        final session = _session;
        if (completed && session != null) _events.add(AudioEnded(session));
      }),
    ];
  }

  static const _confirmationTimeout = Duration(seconds: 8);
  NativePlayer? _native;
  NativePlayer get _player => _native!;
  final _events = StreamController<AudioEvent>.broadcast();
  List<StreamSubscription<Object?>> _subscriptions = const [];
  double _volume = 1;
  Future<void>? _setup;
  int? _session;
  bool _seekable = false;
  _OpenRequest? _opening;
  Completer<Duration?>? _seeking;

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

  @override
  Stream<AudioEvent> get events => _events.stream;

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
    if (_volume != 1) await _player.setVolume(_volume * 100);
    await _player.observeProperty('seeking', _onSeekingChanged);
    await _player.observeProperty('idle-active', (value) async {
      if (value == 'yes' && _session != null) _onError();
    });
  }

  @override
  Future<AudioProgress?> open(String localPath, int session) async {
    final request = _OpenRequest();
    _opening = request;
    try {
      final path = File(localPath).absolute.path;
      if (await FileSystemEntity.type(path) != FileSystemEntityType.file) {
        throw const PlaybackException('The downloaded audio file is missing.');
      }
      if (!identical(_opening, request)) return null;
      _ensurePlayer();
      await (_setup ??= _initialize());
      if (!identical(_opening, request)) return null;
      await _player.pause();
      if (!identical(_opening, request)) return null;
      request.path = path;
      // Pass an absolute filename as a single libmpv command argument instead
      // of passing it through media_kit's temporary text playlist.
      await _player.command(['loadfile', path, 'replace']);
      final result = await request.result.future.timeout(_confirmationTimeout);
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
      _seekable = seekable;
      return AudioProgress(
        session,
        position ?? Duration.zero,
        duration ?? Duration.zero,
        seekable,
      );
    } finally {
      if (identical(_opening, request)) _opening = null;
    }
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
      _events.add(AudioFailed(session));
    }
  }

  void _publishProgress() {
    final session = _session;
    if (session == null || _seeking != null) return;
    final state = _player.state;
    _events.add(
      AudioProgress(session, state.position, state.duration, _seekable),
    );
  }

  Future<Duration?> _readTime(String property) async {
    final seconds = double.tryParse(await _player.getProperty(property));
    if (seconds == null || !seconds.isFinite || seconds < 0) return null;
    final micros = seconds * Duration.microsecondsPerSecond;
    if (micros >= 0x7fffffffffffffff) return null;
    return Duration(microseconds: micros.round());
  }

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> stop() async {
    await _native?.stop();
  }

  @override
  Future<Duration?> seek(Duration position) async {
    final pending = _seeking = Completer<Duration?>();
    try {
      await _player.command([
        'seek',
        (position.inMicroseconds / Duration.microsecondsPerSecond)
            .toStringAsFixed(6),
        'absolute+exact',
      ]);
      return await pending.future.timeout(_confirmationTimeout);
    } finally {
      if (identical(_seeking, pending)) _seeking = null;
    }
  }

  @override
  Future<void> setVolume(double volume) async {
    _volume = volume;
    await _native?.setVolume(volume * 100);
  }

  @override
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

  @override
  Future<void> dispose() async {
    cancelPending();
    await Future.wait(
      _subscriptions.map((subscription) => subscription.cancel()),
    );
    try {
      await _native?.dispose();
    } finally {
      unawaited(_events.close());
    }
  }
}

enum _OpenResult { ready, failed, canceled }

final class _OpenRequest {
  final result = Completer<_OpenResult>();
  String? path;
  bool failed = false;
}
