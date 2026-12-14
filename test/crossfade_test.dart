import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/audio/media_kit_audio.dart';
import 'package:sone/src/library.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/playback.dart';

void main() {
  group('CrossfadePrefs', () {
    test(
      'defaults to disabled at 3 seconds and clamps out-of-range values',
      () {
        const defaults = CrossfadePrefs();
        expect(defaults.enabled, isFalse);
        expect(defaults.durationSeconds, 3);
        expect(defaults.duration, Duration.zero);
        expect(defaults.encode(), '0:3');

        final enabled = defaults.copyWith(enabled: true, durationSeconds: 99);
        expect(enabled.enabled, isTrue);
        expect(enabled.clampedDurationSeconds, 6);
        expect(enabled.duration, const Duration(seconds: 6));
        expect(enabled.encode(), '1:6');

        final low = defaults.copyWith(enabled: true, durationSeconds: 0);
        expect(low.clampedDurationSeconds, 1);
        expect(low.duration, const Duration(seconds: 1));
      },
    );

    test('decode handles valid, malformed, and out-of-bounds payloads', () {
      expect(
        CrossfadePrefs.decode('1:5'),
        const CrossfadePrefs(enabled: true, durationSeconds: 5),
      );
      expect(
        CrossfadePrefs.decode('0:2'),
        const CrossfadePrefs(enabled: false, durationSeconds: 2),
      );
      expect(
        CrossfadePrefs.decode('1:99'),
        const CrossfadePrefs(enabled: true, durationSeconds: 6),
      );
      expect(
        CrossfadePrefs.decode('1:-4'),
        const CrossfadePrefs(enabled: true, durationSeconds: 1),
      );
      expect(CrossfadePrefs.decode('bad'), const CrossfadePrefs());
      expect(
        CrossfadePrefs.decode('1:abc'),
        const CrossfadePrefs(enabled: true),
      );
    });

    test(
      'crossfadeGains keeps symmetric equal-power curve across transition',
      () {
        final start = MediaKitAudioEngine.crossfadeGains(0.0);
        expect(start.inGain, 0.0);
        expect(start.outGain, 1.0);

        final quarter = MediaKitAudioEngine.crossfadeGains(0.25);
        final threeQuarters = MediaKitAudioEngine.crossfadeGains(0.75);
        expect(quarter.inGain, greaterThan(0.35));
        expect(quarter.inGain, closeTo(threeQuarters.outGain, 1e-9));
        expect(
          quarter.inGain * quarter.inGain + quarter.outGain * quarter.outGain,
          closeTo(1.0, 1e-9),
        );

        final mid = MediaKitAudioEngine.crossfadeGains(0.5);
        expect(mid.inGain, closeTo(0.7071, 1e-4));
        expect(mid.outGain, closeTo(0.7071, 1e-4));

        final end = MediaKitAudioEngine.crossfadeGains(1.0);
        expect(end.inGain, closeTo(1.0, 1e-9));
        expect(end.outGain, closeTo(0.0, 1e-9));
      },
    );

    test('persists across LocalLibraryController reopen', () async {
      final dir = Directory.systemTemp.createTempSync('sone_crossfade_db_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dbPath = '${dir.path}/local.sqlite';

      final first = LocalLibraryController.openSync(databasePath: dbPath);
      expect(first.crossfadePrefs, const CrossfadePrefs());
      await first.setCrossfadePrefs(
        const CrossfadePrefs(enabled: true, durationSeconds: 5),
      );
      await first.close();

      final reopened = LocalLibraryController.openSync(databasePath: dbPath);
      addTearDown(reopened.close);
      expect(
        reopened.crossfadePrefs,
        const CrossfadePrefs(enabled: true, durationSeconds: 5),
      );
    });
  });

  group('PlaybackController crossfade', () {
    late _FakeCrossfadeAudio engine;
    late PlaybackController playback;

    setUp(() {
      engine = _FakeCrossfadeAudio();
      playback = PlaybackController(engine, advanceOnEnd: true);
    });

    tearDown(() => playback.dispose());

    test(
      'disabled crossfade never pre-resolves or calls crossfadeTo',
      () async {
        var secondDownloads = 0;
        await playback.setQueue([
          _trackFile(1, '/a'),
          PlayableTrack(_track(2), () async {
            secondDownloads++;
            return '/b';
          }),
        ]);
        final session = engine.activeSession!;
        engine.emitProgress(session, const Duration(seconds: 17));
        await _drain();
        expect(secondDownloads, 0);
        expect(engine.prepareCalls, isEmpty);
        expect(engine.crossfadeCalls, isEmpty);

        engine.emitEnded(session);
        await _drain();
        expect(secondDownloads, 1);
        expect(playback.state.track, _track(2));
        expect(engine.crossfadeCalls, isEmpty);
      },
    );

    test(
      'pre-opens next track in lead window and crossfades on boundary',
      () async {
        playback.setCrossfade(const Duration(seconds: 3));
        var secondDownloads = 0;
        await playback.setQueue([
          _trackFile(1, '/a'),
          PlayableTrack(_track(2), () async {
            secondDownloads++;
            return '/b';
          }),
          _trackFile(3, '/c'),
        ]);
        final sessionA = engine.activeSession!;

        // Outside prepare window (duration 20s, crossfade 3s, lead 4s -> >13s).
        engine.emitProgress(sessionA, const Duration(seconds: 12));
        await _drain();
        expect(secondDownloads, 0);
        expect(engine.prepareCalls, isEmpty);

        // Inside prepare window (remaining 6s <= 7s).
        engine.emitProgress(sessionA, const Duration(seconds: 14));
        await _drain();
        expect(secondDownloads, 1);
        expect(engine.prepareCalls, ['/b']);
        expect(engine.crossfadeCalls, isEmpty);
        expect(playback.state.track, _track(1));

        // Inside crossfade window (remaining 3s <= 3s): overlap starts,
        // while Track 1 remains visible in UI until Track 1 finishes.
        engine.emitProgress(sessionA, const Duration(seconds: 17));
        await _drain();
        expect(engine.crossfadeCalls.length, 1);
        expect(engine.crossfadeCalls.single.path, '/b');
        expect(
          engine.crossfadeCalls.single.duration,
          const Duration(seconds: 3),
        );
        expect(playback.state.track, _track(1));
        expect(playback.state.status, PlaybackStatus.playing);
        expect(playback.state.position, const Duration(seconds: 17));
        expect(playback.state.upcoming, [_track(2), _track(3)]);

        // Track 1 advances through the overlap and hands off at the end.
        engine.emitProgress(sessionA, const Duration(seconds: 19));
        await _drain();
        expect(playback.state.track, _track(1));
        expect(playback.state.position, const Duration(seconds: 19));

        final sessionB = engine.crossfadeCalls.single.session;
        engine.completeCrossfade(
          sessionA,
          sessionB,
          incomingPosition: const Duration(seconds: 3),
        );
        await _drain();
        expect(playback.state.track, _track(2));
        expect(playback.state.status, PlaybackStatus.playing);
        expect(playback.state.position, const Duration(seconds: 3));
        expect(playback.state.upcoming, [_track(3)]);

        // Stale events from track A session are ignored after crossfade handoff.
        engine.emitProgress(sessionA, const Duration(seconds: 20));
        engine.emitEnded(sessionA);
        await _drain();
        expect(playback.state.track, _track(2));
        expect(playback.state.position, const Duration(seconds: 3));
      },
    );

    test('skips crossfade for tracks shorter than 2 * duration + 2s', () async {
      playback.setCrossfade(const Duration(seconds: 3));
      engine.duration = const Duration(seconds: 7); // < 8s minimum
      await playback.setQueue([_trackFile(1, '/a'), _trackFile(2, '/b')]);
      final sessionA = engine.activeSession!;

      engine.emitProgress(sessionA, const Duration(seconds: 5));
      await _drain();
      expect(engine.prepareCalls, isEmpty);
      expect(engine.crossfadeCalls, isEmpty);

      engine.emitEnded(sessionA);
      await _drain();
      expect(playback.state.track, _track(2));
      expect(engine.crossfadeCalls, isEmpty);
    });

    test('RepeatMode.one never crossfades into itself', () async {
      playback.setCrossfade(const Duration(seconds: 3));
      playback.setRepeat(RepeatMode.one);
      await playback.setQueue([_trackFile(1, '/a'), _trackFile(2, '/b')]);
      final sessionA = engine.activeSession!;

      engine.emitProgress(sessionA, const Duration(seconds: 18));
      await _drain();
      expect(engine.prepareCalls, isEmpty);
      expect(engine.crossfadeCalls, isEmpty);

      engine.emitEnded(sessionA);
      await _drain();
      expect(playback.state.track, _track(1));
      expect(engine.openCalls, ['/a', '/a']);
    });

    test('RepeatMode.all crossfades from last track back to first', () async {
      playback.setCrossfade(const Duration(seconds: 3));
      playback.setRepeat(RepeatMode.all);
      await playback.setQueue([
        _trackFile(1, '/a'),
        _trackFile(2, '/b'),
      ], index: 1);
      final sessionB = engine.activeSession!;

      engine.emitProgress(sessionB, const Duration(seconds: 14));
      await _drain();
      expect(engine.prepareCalls, ['/a']);

      engine.emitProgress(sessionB, const Duration(seconds: 17));
      await _drain();
      expect(engine.crossfadeCalls.length, 1);
      expect(engine.crossfadeCalls.single.path, '/a');
      expect(playback.state.track, _track(2));

      engine.completeCrossfade(sessionB, engine.crossfadeCalls.single.session);
      await _drain();
      expect(playback.state.track, _track(1));
      expect(playback.state.upcoming, [_track(2)]);
    });

    test(
      'last track without RepeatMode.all stops normally without crossfade',
      () async {
        playback.setCrossfade(const Duration(seconds: 3));
        await playback.setQueue([
          _trackFile(1, '/a'),
          _trackFile(2, '/b'),
        ], index: 1);
        final sessionB = engine.activeSession!;

        engine.emitProgress(sessionB, const Duration(seconds: 18));
        await _drain();
        expect(engine.prepareCalls, isEmpty);
        expect(engine.crossfadeCalls, isEmpty);

        engine.emitEnded(sessionB);
        await _drain();
        expect(playback.state.status, PlaybackStatus.stopped);
      },
    );

    test(
      'queue mutations cancel prepared track and prepare the new next track',
      () async {
        playback.setCrossfade(const Duration(seconds: 3));
        await playback.setQueue([
          _trackFile(1, '/a'),
          _trackFile(2, '/b'),
          _trackFile(3, '/c'),
        ]);
        final sessionA = engine.activeSession!;

        engine.emitProgress(sessionA, const Duration(seconds: 14));
        await _drain();
        expect(engine.prepareCalls, ['/b']);
        expect(engine.cancelPreparedCount, 0);

        // Reorder upcoming so /c becomes next.
        playback.moveUpcoming(1, 0);
        await _drain();
        expect(engine.cancelPreparedCount, 1);

        engine.emitProgress(sessionA, const Duration(seconds: 15));
        await _drain();
        expect(engine.prepareCalls, ['/b', '/c']);

        // Trigger crossfade uses the newly prepared /c.
        engine.emitProgress(sessionA, const Duration(seconds: 17));
        await _drain();
        expect(engine.crossfadeCalls.single.path, '/c');
        expect(playback.state.track, _track(1));

        engine.completeCrossfade(
          sessionA,
          engine.crossfadeCalls.single.session,
        );
        await _drain();
        expect(playback.state.track, _track(3));
      },
    );

    test(
      'seeking backward cancels prepared/incoming track; seeking into window keeps current track until fade ends',
      () async {
        playback.setCrossfade(const Duration(seconds: 3));
        await playback.setQueue([_trackFile(1, '/a'), _trackFile(2, '/b')]);
        final sessionA = engine.activeSession!;

        engine.emitProgress(sessionA, const Duration(seconds: 14));
        await _drain();
        expect(engine.prepareCalls, ['/b']);

        // Seek back to 4s (outside lead window) -> cancels prepared slot.
        await playback.seek(const Duration(seconds: 4));
        await _drain();
        expect(engine.cancelPreparedCount, 1);

        // Seek straight into last 2 seconds while playing -> starts 2s fade
        // but keeps Track 1 in the player until Track 1 finishes!
        await playback.seek(const Duration(seconds: 18));
        await _drain();
        expect(engine.crossfadeCalls.length, 1);
        expect(
          engine.crossfadeCalls.single.duration,
          const Duration(seconds: 2),
        );
        expect(playback.state.track, _track(1));
        expect(playback.state.position, const Duration(seconds: 18));

        // Seeking back out mid-crossfade cancels incoming Track 2 and keeps Track 1.
        await playback.seek(const Duration(seconds: 6));
        await _drain();
        expect(playback.state.track, _track(1));
        expect(playback.state.position, const Duration(seconds: 6));

        // Old crossfade completion cannot switch after seek canceled it.
        engine.completeCrossfade(
          sessionA,
          engine.crossfadeCalls.single.session,
        );
        await _drain();
        expect(playback.state.track, _track(1));

        // Seeking into window again completes normally at end of fade.
        await playback.seek(const Duration(seconds: 18));
        await _drain();
        expect(engine.crossfadeCalls.length, 2);
        expect(playback.state.track, _track(1));
        engine.completeCrossfade(
          sessionA,
          engine.crossfadeCalls.last.session,
          incomingPosition: const Duration(seconds: 2),
        );
        await _drain();
        expect(playback.state.track, _track(2));
        expect(playback.state.position, const Duration(seconds: 2));
      },
    );

    test(
      'seeking into window while paused does not trigger crossfade until play',
      () async {
        playback.setCrossfade(const Duration(seconds: 3));
        await playback.setQueue([_trackFile(1, '/a'), _trackFile(2, '/b')]);
        await playback.pause();
        await playback.seek(const Duration(seconds: 18));
        await _drain();
        expect(engine.crossfadeCalls, isEmpty);
        expect(playback.state.track, _track(1));
        expect(playback.state.status, PlaybackStatus.paused);
      },
    );

    test(
      'failed next track preparation never interrupts current track',
      () async {
        playback.setCrossfade(const Duration(seconds: 3));
        var failNext = true;
        await playback.setQueue([
          _trackFile(1, '/a'),
          PlayableTrack(_track(2), () async {
            if (failNext) throw StateError('download failed');
            return '/b';
          }),
        ]);
        final sessionA = engine.activeSession!;

        engine.emitProgress(sessionA, const Duration(seconds: 14));
        engine.emitProgress(sessionA, const Duration(seconds: 18));
        await _drain();

        expect(playback.state.track, _track(1));
        expect(playback.state.error, isNull);
        expect(playback.state.status, PlaybackStatus.playing);
        expect(engine.crossfadeCalls, isEmpty);

        // Once track A finishes, normal transition runs (and succeeds if fixed).
        failNext = false;
        engine.emitEnded(sessionA);
        await _drain();
        expect(playback.state.track, _track(2));
        expect(playback.state.status, PlaybackStatus.playing);
      },
    );

    test(
      'crossfadeTo failure leaves current track playing and blocks retry for session',
      () async {
        playback.setCrossfade(const Duration(seconds: 3));
        engine.failCrossfade = true;
        await playback.setQueue([_trackFile(1, '/a'), _trackFile(2, '/b')]);
        final sessionA = engine.activeSession!;

        engine.emitProgress(sessionA, const Duration(seconds: 14));
        await _drain();
        engine.emitProgress(sessionA, const Duration(seconds: 17));
        await _drain();

        expect(playback.state.track, _track(1));
        expect(playback.state.status, PlaybackStatus.playing);
        expect(playback.state.error, isNull);

        // Subsequent progress ticks don't spam crossfadeTo.
        engine.emitProgress(sessionA, const Duration(seconds: 18));
        await _drain();
        expect(engine.crossfadeCalls.length, 1);

        engine.failCrossfade = false;
        engine.emitEnded(sessionA);
        await _drain();
        expect(playback.state.track, _track(2));
      },
    );

    test(
      'pause racing with startCrossfade cancels crossfade and keeps track A paused',
      () async {
        playback.setCrossfade(const Duration(seconds: 3));
        await playback.setQueue([_trackFile(1, '/a'), _trackFile(2, '/b')]);
        final sessionA = engine.activeSession!;

        engine.emitProgress(sessionA, const Duration(seconds: 14));
        await _drain();

        final crossfadeStarted = Completer<void>();
        final crossfadeGate = Completer<void>();
        engine.onCrossfadeStarted = crossfadeStarted;
        engine.crossfadeGate = crossfadeGate;

        engine.emitProgress(sessionA, const Duration(seconds: 17));
        await crossfadeStarted.future;

        final pauseFuture = playback.pause();
        crossfadeGate.complete();
        await pauseFuture;
        await _drain();

        expect(playback.state.track, _track(1));
        expect(playback.state.status, PlaybackStatus.paused);
        expect(engine.playing, isFalse);
        expect(engine.cancelCrossfadeCount, greaterThanOrEqualTo(1));
        expect(engine.pauseCount, greaterThanOrEqualTo(1));
      },
    );

    test(
      'next() racing with startCrossfade discards crossfade and plays requested track',
      () async {
        playback.setCrossfade(const Duration(seconds: 3));
        await playback.setQueue([
          _trackFile(1, '/a'),
          _trackFile(2, '/b'),
          _trackFile(3, '/c'),
        ]);
        final sessionA = engine.activeSession!;

        engine.emitProgress(sessionA, const Duration(seconds: 14));
        await _drain();

        final crossfadeStarted = Completer<void>();
        final crossfadeGate = Completer<void>();
        engine.onCrossfadeStarted = crossfadeStarted;
        engine.crossfadeGate = crossfadeGate;

        engine.emitProgress(sessionA, const Duration(seconds: 17));
        await crossfadeStarted.future;

        final skipFuture = playback.playUpcoming(1); // Skip directly to /c
        crossfadeGate.complete();
        await skipFuture;
        await _drain();

        expect(playback.state.track, _track(3));
        expect(playback.state.status, PlaybackStatus.playing);
        expect(engine.loadedPath, '/c');
      },
    );

    test(
      'disabling crossfade mid-overlap calls cancelCrossfade and preserves current track and volume',
      () async {
        await playback.setVolume(0.65);
        playback.setCrossfade(const Duration(seconds: 3));
        await playback.setQueue([_trackFile(1, '/a'), _trackFile(2, '/b')]);
        final sessionA = engine.activeSession!;

        engine.emitProgress(sessionA, const Duration(seconds: 14));
        await _drain();
        engine.emitProgress(sessionA, const Duration(seconds: 17));
        await _drain();

        expect(playback.state.track, _track(1));
        expect(playback.state.volume, 0.65);

        playback.setCrossfade(Duration.zero);
        await _drain();
        expect(engine.cancelCrossfadeCount, 1);
        expect(playback.state.track, _track(1));
      },
    );
  });
}

Future<void> _drain() async {
  for (var i = 0; i < 6; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

const _trackList = [
  Track(
    chatId: 1,
    messageId: 1,
    title: 'Track 1',
    artist: 'Artist 1',
    duration: Duration(seconds: 20),
  ),
  Track(
    chatId: 1,
    messageId: 2,
    title: 'Track 2',
    artist: 'Artist 2',
    duration: Duration(seconds: 20),
  ),
  Track(
    chatId: 1,
    messageId: 3,
    title: 'Track 3',
    artist: 'Artist 3',
    duration: Duration(seconds: 20),
  ),
];

Track _track(int id) => _trackList[id - 1];

PlayableTrack _trackFile(int id, String path) =>
    PlayableTrack(_track(id), () async => path);

final class _FakeCrossfadeAudio implements CrossfadeAudioEngine {
  Duration duration = const Duration(seconds: 20);
  final _events = StreamController<AudioEvent>.broadcast(sync: true);

  String? loadedPath;
  int? activeSession;
  bool playing = false;
  double volume = 1.0;

  final openCalls = <String>[];
  final prepareCalls = <String>[];
  final crossfadeCalls = <({String path, int session, Duration duration})>[];
  int cancelPreparedCount = 0;
  int cancelCrossfadeCount = 0;
  int pauseCount = 0;

  bool failCrossfade = false;
  Completer<void>? onCrossfadeStarted;
  Completer<void>? crossfadeGate;
  bool _pendingCanceled = false;

  @override
  Stream<AudioEvent> get events => _events.stream;

  @override
  Future<AudioProgress?> open(String localPath, int session) async {
    _pendingCanceled = false;
    openCalls.add(localPath);
    loadedPath = localPath;
    activeSession = session;
    return AudioProgress(session, Duration.zero, duration, true);
  }

  @override
  Future<bool> prepareNext(String localPath) async {
    prepareCalls.add(localPath);
    return true;
  }

  @override
  Future<void> cancelPrepared() async {
    cancelPreparedCount++;
  }

  @override
  Future<bool> startCrossfade(
    String localPath,
    int nextSession,
    Duration duration,
  ) async {
    _pendingCanceled = false;
    crossfadeCalls.add((
      path: localPath,
      session: nextSession,
      duration: duration,
    ));
    onCrossfadeStarted?.complete();
    onCrossfadeStarted = null;
    if (crossfadeGate != null) {
      await crossfadeGate!.future;
      crossfadeGate = null;
    }
    if (_pendingCanceled) return false;
    if (failCrossfade) throw StateError('crossfade open failed');
    playing = true;
    return true;
  }

  void completeCrossfade(
    int fromSession,
    int nextSession, {
    Duration incomingPosition = Duration.zero,
  }) {
    loadedPath = crossfadeCalls.last.path;
    activeSession = nextSession;
    _events.add(
      AudioCrossfadeCompleted(
        fromSession,
        nextSession,
        AudioProgress(nextSession, incomingPosition, duration, true),
      ),
    );
  }

  @override
  Future<void> cancelCrossfade() async {
    cancelCrossfadeCount++;
  }

  @override
  Future<void> play() async {
    playing = true;
  }

  @override
  Future<void> pause() async {
    pauseCount++;
    playing = false;
  }

  @override
  Future<void> stop() async {
    playing = false;
    loadedPath = null;
    activeSession = null;
  }

  @override
  Future<Duration?> seek(Duration position) async => position;

  @override
  Future<void> setVolume(double volume) async {
    this.volume = volume;
  }

  @override
  void cancelPending() {
    _pendingCanceled = true;
  }

  void emitProgress(int session, Duration position) {
    _events.add(AudioProgress(session, position, duration, true));
  }

  void emitEnded(int session) {
    _events.add(AudioEnded(session));
  }

  @override
  Future<void> dispose() async {
    await stop();
    await _events.close();
  }
}
