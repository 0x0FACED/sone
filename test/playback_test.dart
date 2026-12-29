import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/library.dart';
import 'package:sone/src/platform/desktop_audio_focus.dart';
import 'package:sone/src/playback.dart';
import 'package:sone/src/playback_rate.dart';

void main() {
  Future<void> waitFor(bool Function() condition) async {
    for (var i = 0; i < 200 && !condition(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(condition(), isTrue);
  }

  late _FakeAudio engine;
  late PlaybackController playback;

  setUp(() {
    engine = _FakeAudio();
    playback = PlaybackController(engine);
  });
  tearDown(() => playback.dispose());

  test(
    'only the chosen track downloads and stale success cannot play',
    () async {
      final started = Completer<void>();
      final firstDownload = Completer<String>();
      final selection = playback.setQueue([
        PlayableTrack(_first, () {
          started.complete();
          return firstDownload.future;
        }),
        _secondFile,
      ]);
      await started.future;
      expect(engine.playing, isFalse);
      expect(playback.state.status, PlaybackStatus.stopped);
      expect(playback.state.isLoading, isTrue);
      expect(playback.state.canSeek, isFalse);
      expect(playback.state.duration, Duration.zero);
      expect(playback.state.upcoming, [_second]);

      await playback.next();
      expect(engine.loadedPath, '/second');
      expect(engine.playing, isTrue);
      expect(playback.state.track, _second);
      expect(playback.state.isLoading, isFalse);

      firstDownload.complete('/first');
      await selection;
      expect(engine.loadedPath, '/second');
      expect(engine.playing, isTrue);
      expect(playback.state.track, _second);
      expect(playback.state.error, isNull);
      expect(playback.state.isLoading, isFalse);
    },
  );

  test('stale download failure never stops the new track', () async {
    final started = Completer<void>();
    final firstDownload = Completer<String>();
    final selection = playback.setQueue([
      PlayableTrack(_first, () {
        started.complete();
        return firstDownload.future;
      }),
      _secondFile,
    ]);
    await started.future;
    await playback.next();
    firstDownload.completeError(StateError('old download failed'));
    await selection;

    expect(playback.state.error, isNull);
    expect(playback.state.status, PlaybackStatus.playing);
    expect(engine.loadedPath, '/second');
    expect(engine.playing, isTrue);
  });

  test(
    'current source failure remains stopped and retains its safe message',
    () async {
      const failure = PlaybackException('Telegram download timed out.');
      await expectLater(
        playback.setQueue([PlayableTrack(_first, () async => throw failure)]),
        throwsA(same(failure)),
      );

      expect(playback.state.error, same(failure));
      expect(playback.state.track, _first);
      expect(playback.state.status, PlaybackStatus.stopped);
      expect(engine.playing, isFalse);
    },
  );

  test('an unconfirmed open is never reported as playing', () async {
    engine.rejectPath = '/first';
    await expectLater(
      playback.setQueue([_firstFile]),
      throwsA(isA<PlaybackException>()),
    );
    expect(playback.state.error, isA<PlaybackException>());
    expect(playback.state.status, PlaybackStatus.stopped);
    expect(engine.playing, isFalse);

    engine.rejectPath = null;
    await playback.play();
    expect(playback.state.error, isNull);
    expect(playback.state.status, PlaybackStatus.playing);
    expect(engine.playing, isTrue);
  });

  test(
    'upcoming mutations change the actual order without reopening',
    () async {
      await playback.setQueue([
        _firstFile,
        _secondFile,
        _thirdFile,
      ], play: false);
      final currentSession = engine.session;
      final originalOrder = playback.state.upcoming;
      expect(originalOrder, [_second, _third]);
      expect(() => originalOrder.clear(), throwsUnsupportedError);

      playback.moveUpcoming(1, 0);
      playback.removeUpcoming(1);
      await playback.addToQueue(_secondFile);
      await playback.addToQueue(_otherChatFile, playNext: true);
      expect(playback.state.upcoming, [_otherChat, _third, _second]);
      await playback.addToQueue(_thirdFile, playNext: true);
      await playback.addToQueue(_firstFile);
      expect(playback.state.upcoming, [_third, _otherChat, _second]);
      expect(originalOrder, [_second, _third]);
      expect(engine.session, currentSession);
      expect(engine.loadedPath, '/first');

      await playback.next();
      expect(playback.state.track, _third);
      expect(playback.state.status, PlaybackStatus.paused);
      expect(playback.state.upcoming, [_otherChat, _second]);
      await playback.playUpcoming(1);
      expect(playback.state.track, _second);
      expect(playback.state.status, PlaybackStatus.playing);
      expect(playback.state.upcoming, isEmpty);
      expect(playback.state.canNext, isFalse);
      await playback.previous();
      expect(playback.state.track, _otherChat);
      expect(playback.state.upcoming, [_second]);
    },
  );

  test('adding to an empty queue selects without fetching media', () async {
    var downloads = 0;
    await playback.addToQueue(
      PlayableTrack(_first, () async {
        downloads++;
        return '/first';
      }),
    );
    expect(playback.state.track, _first);
    expect(playback.state.status, PlaybackStatus.stopped);
    expect(playback.state.isLoading, isFalse);
    expect(downloads, 0);
    expect(engine.loadedPath, isNull);

    await playback.play();
    expect(downloads, 1);
    expect(playback.state.status, PlaybackStatus.playing);
  });

  test(
    'shuffle includes all other tracks and restores original order when disabled',
    () async {
      await playback.setQueue(
        [_firstFile, _secondFile, _thirdFile, _otherChatFile],
        index: 1,
        play: false,
      );
      final session = engine.session;
      playback.setShuffle(true);
      final order = playback.state.upcoming;
      expect(playback.state.shuffle, isTrue);
      expect(order, unorderedEquals([_first, _third, _otherChat]));
      expect(playback.state.track, _second);
      expect(playback.state.canPrevious, isFalse);
      expect(engine.session, session);

      await playback.next();
      final playedSecond = playback.state.track!;
      expect(playback.state.canPrevious, isTrue);
      await playback.previous();
      expect(playback.state.track, _second);

      await playback.next();
      expect(playback.state.track, playedSecond);
      final sessionBeforeUnshuffle = engine.session;

      playback.setShuffle(false);
      expect(playback.state.shuffle, isFalse);
      expect(playback.state.track, playedSecond);
      expect(engine.session, sessionBeforeUnshuffle);
      final linearAll = [_first, _second, _third, _otherChat];
      final restoredPos = linearAll.indexOf(playedSecond);
      expect(playback.state.upcoming, linearAll.sublist(restoredPos + 1));
      expect(playback.state.canPrevious, restoredPos > 0);
    },
  );

  test(
    'starting a queue at a middle index while shuffle is on includes preceding tracks',
    () async {
      playback.setShuffle(true);
      await playback.setQueue(
        [_firstFile, _secondFile, _thirdFile, _otherChatFile],
        index: 2,
        play: false,
      );
      expect(playback.state.track, _third);
      expect(
        playback.state.upcoming,
        unorderedEquals([_first, _second, _otherChat]),
      );
      expect(playback.state.canPrevious, isFalse);

      playback.setShuffle(false);
      expect(playback.state.track, _third);
      expect(playback.state.upcoming, [_otherChat]);
      await playback.previous();
      expect(playback.state.track, _second);
      await playback.previous();
      expect(playback.state.track, _first);
    },
  );

  test('next and previous preserve transport intent', () async {
    var secondDownloads = 0;
    await playback.setQueue([
      _firstFile,
      PlayableTrack(_second, () async {
        secondDownloads++;
        return '/second';
      }),
    ]);
    expect(secondDownloads, 0);
    await playback.pause();
    await playback.next();
    expect(secondDownloads, 1);
    expect(engine.loadedPath, '/second');
    expect(engine.playing, isFalse);
    expect(playback.state.status, PlaybackStatus.paused);
    expect(playback.state.canPlay, isTrue);
    expect(playback.state.canPause, isTrue);

    await playback.previous();
    expect(engine.loadedPath, '/first');
    expect(playback.state.status, PlaybackStatus.paused);
    await playback.stop();
    await playback.next();
    expect(secondDownloads, 1);
    expect(playback.state.track, _second);
    expect(playback.state.status, PlaybackStatus.stopped);
    expect(engine.loadedPath, isNull);
    await playback.play();
    expect(secondDownloads, 2);
    expect(engine.playing, isTrue);
    expect(playback.state.status, PlaybackStatus.playing);
  });

  test('pause while loading is honored when media becomes ready', () async {
    final started = Completer<void>();
    final download = Completer<String>();
    final selection = playback.setQueue([
      PlayableTrack(_first, () {
        started.complete();
        return download.future;
      }),
    ]);
    await started.future;
    await playback.pause();
    download.complete('/first');
    await selection;

    expect(engine.loadedPath, '/first');
    expect(engine.playing, isFalse);
    expect(playback.state.status, PlaybackStatus.paused);
  });

  test(
    'desktop ducking cannot survive pause or a lost activity stream',
    () async {
      await playback.dispose();
      engine = _FakeAudio();
      final activity = StreamController<bool>.broadcast(sync: true);
      addTearDown(activity.close);
      playback = PlaybackController(
        engine,
        focus: DesktopAudioFocus(activity: activity.stream),
      );
      expect(playback.duckingVolumePercent, 70);
      await playback.setQueue([_firstFile]);
      activity.add(true);
      await waitFor(() => engine.volume < 1);
      expect(engine.volume, closeTo(0.7, 1e-9));
      await playback.pause();
      expect(engine.volume, 1);
      expect(activity.hasListener, isFalse);
      activity.add(true);
      await playback.play();
      expect(engine.volume, 1);
      final change = playback.setVolume(0.5);
      activity.add(true);
      await change;
      await waitFor(() => engine.volume < 0.5);
      await activity.close();
      await waitFor(() => engine.volume == 0.5);
      expect(playback.state.status, PlaybackStatus.playing);
    },
  );

  group('platform audio focus', () {
    late _FakeFocus focus;

    setUp(() async {
      await playback.dispose();
      engine = _FakeAudio();
      focus = _FakeFocus();
      playback = PlaybackController(engine, advanceOnEnd: true, focus: focus);
      addTearDown(focus.close);
    });

    test(
      'denial leaves the selected queue and position ready to retry',
      () async {
        focus.granted = false;
        await playback.setQueue([_firstFile, _secondFile]);
        expect(focus.requests, 1);
        expect(engine.playCount, 0);
        expect(playback.state.status, PlaybackStatus.paused);
        expect(playback.state.error, isA<PlaybackException>());
        expect(playback.state.upcoming, [_second]);
        await playback.seek(const Duration(seconds: 4));

        focus.granted = true;
        await playback.play();
        expect(focus.requests, 2);
        expect(engine.playCount, 1);
        expect(playback.state.error, isNull);
        expect(playback.state.position, const Duration(seconds: 4));
        expect(playback.state.status, PlaybackStatus.playing);
      },
    );

    test('pause while awaiting focus discards even a later grant', () async {
      final result = focus.pending = Completer<bool>();
      final requested = focus.requested = Completer<void>();
      final selection = playback.setQueue([_firstFile, _secondFile]);
      await requested.future;
      expect(engine.playCount, 0);
      final pause = playback.pause();
      result.complete(true);
      await Future.wait([selection, pause]);
      expect(engine.playCount, 0);
      expect(focus.releases, 1);
      expect(playback.state.status, PlaybackStatus.paused);
      expect(playback.state.isLoading, isFalse);
      expect(playback.state.upcoming, [_second]);
    });

    test('a new play after interruption requests its own focus', () async {
      final result = focus.pending = Completer<bool>();
      final requested = focus.requested = Completer<void>();
      final selection = playback.setQueue([_firstFile]);
      await requested.future;
      focus.interrupt();
      final resume = playback.play();
      result.complete(true);
      await Future.wait([selection, resume]);
      expect(focus.requests, 2);
      expect(focus.releases, 1);
      expect(engine.playCount, 1);
      expect(playback.state.status, PlaybackStatus.playing);
    });

    test(
      'interruption pauses an open track without changing position',
      () async {
        await playback.setQueue([_firstFile, _secondFile]);
        await playback.seek(const Duration(seconds: 4));
        final paused = playback.changes.firstWhere(
          (state) => state.status == PlaybackStatus.paused,
        );
        focus.interrupt();
        await paused;
        expect(engine.playing, isFalse);
        expect(playback.state.position, const Duration(seconds: 4));
        expect(playback.state.upcoming, [_second]);
        expect(focus.releases, 1);
        expect(engine.playCount, 1);
      },
    );

    test(
      'ducking lowers engine volume and restore keeps the user volume',
      () async {
        expect(playback.duckingVolumePercent, 20);
        await playback.setVolume(0.8);
        await playback.setQueue([_firstFile]);
        expect(playback.state.status, PlaybackStatus.playing);
        expect(engine.volume, closeTo(0.8, 1e-9));

        focus.duck();
        await waitFor(() => (engine.volume - 0.16).abs() < 1e-9);
        expect(playback.state.volume, closeTo(0.8, 1e-9));
        expect(playback.state.status, PlaybackStatus.playing);

        await playback.setVolume(0.5);
        expect(playback.state.volume, closeTo(0.5, 1e-9));
        expect(engine.volume, closeTo(0.1, 1e-9));

        focus.restore();
        await waitFor(() => (engine.volume - 0.5).abs() < 1e-9);
        expect(playback.state.volume, closeTo(0.5, 1e-9));
        expect(playback.state.status, PlaybackStatus.playing);
      },
    );

    test(
      'ducking uses the latest remaining volume without changing user volume',
      () async {
        await playback.setVolume(0.8);
        await playback.setQueue([_firstFile]);
        await playback.setDuckingVolumePercent(25);
        expect(engine.volume, 0.8);

        focus.duck();
        await playback.setVolume(0.8);
        expect(engine.volume, closeTo(0.2, 1e-9));

        await playback.setDuckingVolumePercent(0);
        expect(engine.volume, 0);
        await playback.setVolume(0.6);
        expect(playback.state.volume, 0.6);
        expect(engine.volume, 0);
        expect(playback.state.status, PlaybackStatus.playing);

        await playback.setDuckingVolumePercent(100);
        expect(engine.volume, 0.6);
        await playback.setDuckingVolumePercent(50);
        expect(engine.volume, closeTo(0.3, 1e-9));

        final change = playback.setDuckingVolumePercent(40);
        focus.restore();
        await change;
        await playback.setVolume(0.6);
        expect(engine.volume, 0.6);
        expect(playback.state.volume, 0.6);

        focus.duck();
        await playback.setVolume(0.6);
        expect(engine.volume, closeTo(0.24, 1e-9));
      },
    );

    test(
      'transient focus loss pauses without releasing focus and resumes on gain',
      () async {
        await playback.setQueue([_firstFile]);
        expect(focus.requests, 1);
        expect(engine.playing, isTrue);
        focus.duck();
        await playback.setVolume(1);
        expect(engine.volume, closeTo(0.2, 1e-9));

        focus.transientInterrupt();
        await waitFor(
          () =>
              !engine.playing && playback.state.status == PlaybackStatus.paused,
        );
        expect(focus.releases, 0);

        focus.restore();
        await waitFor(
          () =>
              engine.playing && playback.state.status == PlaybackStatus.playing,
        );
        expect(focus.releases, 0);
        expect(engine.playCount, 2);
        expect(engine.volume, 1);
      },
    );

    test(
      'explicit pause during a transient interruption cancels automatic resume',
      () async {
        await playback.setQueue([_firstFile]);
        focus.transientInterrupt();
        await waitFor(() => !engine.playing);

        await playback.pause();
        expect(focus.releases, 1);
        focus.restore();
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(engine.playing, isFalse);
        expect(playback.state.status, PlaybackStatus.paused);
        expect(engine.playCount, 1);
      },
    );

    test('route loss cancels auto-advance while the next file loads', () async {
      final started = Completer<void>();
      final download = Completer<String>();
      await playback.setQueue([
        _firstFile,
        PlayableTrack(_second, () {
          started.complete();
          return download.future;
        }),
        _thirdFile,
      ]);
      engine.complete(engine.session!);
      await started.future;
      final ready = playback.changes.firstWhere(
        (state) => state.track == _second && !state.isLoading,
      );
      focus.interrupt();
      download.complete('/second');
      await ready;
      expect(playback.state.status, PlaybackStatus.paused);
      expect(playback.state.upcoming, [_third]);
      expect(engine.playCount, 1);
      expect(focus.releases, 1);

      await playback.play();
      expect(engine.playCount, 2);
      expect(focus.requests, 2);
    });

    test(
      'an uninterrupted auto-advance retains focus until exhausted',
      () async {
        await playback.setQueue([_firstFile, _secondFile]);
        final advanced = playback.changes.firstWhere(
          (state) =>
              state.track == _second && state.status == PlaybackStatus.playing,
        );
        engine.complete(engine.session!);
        await advanced;
        expect(focus.requests, 1);
        expect(focus.releases, 0);
        final released = focus.released = Completer<void>();
        engine.complete(engine.session!);
        await released.future;
        expect(focus.releases, 1);
        expect(playback.state.status, PlaybackStatus.stopped);
      },
    );

    test(
      'stop, restart, and dispose all release the appropriate focus',
      () async {
        await playback.setQueue([_firstFile]);
        await playback.stop();
        expect(focus.releases, 1);
        await playback.play();
        expect(focus.requests, 2);
        await playback.dispose();
        expect(focus.releases, 2);
      },
    );
  });

  test(
    'seek bounds use engine duration and emit committed positions',
    () async {
      await playback.setQueue([_firstFile], play: false);
      final positions = <Duration>[];
      final subscription = playback.seeked.listen(positions.add);
      addTearDown(subscription.cancel);
      expect(playback.state.duration, const Duration(seconds: 10));
      engine.send(const Duration(seconds: 1), engine.session!);

      engine.seekCorrection = const Duration(milliseconds: -10);
      await playback.seekBy(const Duration(microseconds: 0x7fffffffffffffff));
      expect(playback.state.position, const Duration(milliseconds: 9990));
      expect(positions, [const Duration(milliseconds: 9990)]);

      engine.seekCorrection = Duration.zero;
      await playback.seekBy(
        const Duration(microseconds: -0x7fffffffffffffff - 1),
      );
      expect(playback.state.position, Duration.zero);
      expect(positions.last, Duration.zero);
      expect(engine.playing, isFalse);
      await playback.stop();
      expect(playback.state.status, PlaybackStatus.stopped);
      expect(playback.state.duration, const Duration(seconds: 10));
    },
  );

  test(
    'switch cancels seek confirmation and ignores old media events',
    () async {
      await playback.setQueue([_firstFile, _secondFile]);
      final previousSession = engine.session!;
      final positions = <Duration>[];
      final subscription = playback.seeked.listen(positions.add);
      addTearDown(subscription.cancel);
      final seekStarted = engine.seekStarted = Completer<void>();
      final seeking = playback.seek(const Duration(seconds: 3));
      await seekStarted.future;

      await playback.next();
      await seeking;
      engine.send(const Duration(seconds: 5), previousSession);
      engine.complete(previousSession);

      expect(engine.loadedPath, '/second');
      expect(engine.playing, isTrue);
      expect(playback.state.track, _second);
      expect(playback.state.position, Duration.zero);
      expect(playback.state.status, PlaybackStatus.playing);
      expect(positions, isEmpty);
    },
  );

  test('engine progress and completion do not fetch the next entry', () async {
    var secondDownloads = 0;
    await playback.setQueue([
      _firstFile,
      PlayableTrack(_second, () async {
        secondDownloads++;
        return '/second';
      }),
    ]);
    final session = engine.session!;
    engine.send(const Duration(seconds: 4), session);
    expect(playback.state.position, const Duration(seconds: 4));
    engine.complete(session);

    expect(playback.state.status, PlaybackStatus.stopped);
    expect(playback.state.track, _first);
    expect(playback.state.canSeek, isFalse);
    expect(secondDownloads, 0);
  });

  for (final duration in [
    Duration.zero,
    const Duration(seconds: 9),
    const Duration(seconds: 11),
  ]) {
    test(
      'queue waits for natural EOF with engine duration $duration',
      () async {
        await playback.dispose();
        engine = _FakeAudio()..duration = duration;
        playback = PlaybackController(engine, advanceOnEnd: true);
        await playback.setQueue([_firstFile, _secondFile]);
        final firstSession = engine.session!;

        // The file really lasts 10.1 seconds. Missing/rounded engine timing
        // and the 30-second catalog tag must never schedule its transition.
        for (final position in [
          const Duration(seconds: 9),
          const Duration(seconds: 10),
          const Duration(milliseconds: 10100),
        ]) {
          engine.send(position, firstSession);
          expect(playback.state.track, _first);
          expect(playback.state.status, PlaybackStatus.playing);
          expect(engine.loadedPath, '/first');
          expect(engine.playing, isTrue);
          expect(engine.session, firstSession);
        }

        final advanced = playback.changes.firstWhere(
          (state) =>
              state.track == _second && state.status == PlaybackStatus.playing,
        );
        engine.complete(firstSession);
        await advanced;
        final secondSession = engine.session!;
        engine.complete(firstSession);
        expect(playback.state.track, _second);
        expect(playback.state.status, PlaybackStatus.playing);
        expect(engine.session, secondSession);

        // The final entry stops only at its own EOF; playing afterwards
        // creates a new session which late completions cannot stop.
        engine.send(const Duration(milliseconds: 10100), secondSession);
        expect(playback.state.status, PlaybackStatus.playing);
        engine.complete(secondSession);
        expect(playback.state.status, PlaybackStatus.stopped);
        expect(playback.state.track, _second);
        await playback.play();
        engine.complete(secondSession);
        expect(playback.state.status, PlaybackStatus.playing);
        expect(engine.playing, isTrue);
        expect(engine.loadedPath, '/second');
      },
    );
  }

  test('opted-in completion advances once through the edited queue', () async {
    await playback.dispose();
    engine = _FakeAudio();
    playback = PlaybackController(engine, advanceOnEnd: true);
    await playback.setQueue([_firstFile, _secondFile, _thirdFile]);
    final firstSession = engine.session!;
    playback.moveUpcoming(1, 0);
    final advanced = playback.changes.firstWhere(
      (state) =>
          state.track == _third && state.status == PlaybackStatus.playing,
    );

    engine.complete(firstSession);
    expect(playback.state.isLoading, isTrue);
    engine.complete(firstSession);
    await advanced;
    engine.complete(firstSession);
    expect(playback.state.track, _third);
    expect(playback.state.upcoming, [_second]);
    expect(playback.state.isLoading, isFalse);
    expect(engine.loadedPath, '/third');
  });

  test('repeat one reopens the current entry and repeat all wraps', () async {
    await playback.setQueue([_firstFile, _secondFile], index: 1);
    expect(playback.state.canNext, isFalse);
    playback.setRepeat(RepeatMode.one);
    final secondSession = engine.session!;
    engine.send(const Duration(seconds: 10), secondSession);
    expect(playback.state.status, PlaybackStatus.playing);
    expect(engine.session, secondSession);
    final restarted = playback.changes.firstWhere(
      (state) =>
          state.track == _second && state.status == PlaybackStatus.playing,
    );
    engine.complete(secondSession);
    await restarted;
    expect(engine.session, isNot(secondSession));
    expect(playback.state.canNext, isFalse);
    final repeatedSession = engine.session;
    engine.complete(secondSession);
    expect(engine.session, repeatedSession);
    expect(playback.state.status, PlaybackStatus.playing);

    playback.setRepeat(RepeatMode.all);
    expect(playback.state.canNext, isTrue);
    final wrapped = playback.changes.firstWhere(
      (state) =>
          state.track == _first && state.status == PlaybackStatus.playing,
    );
    engine.complete(engine.session!);
    await wrapped;
    expect(playback.state.upcoming, [_second]);
    expect(engine.loadedPath, '/first');
  });

  test('volume is clamped and stays set across tracks', () async {
    await playback.setVolume(-0.25);
    expect(playback.state.volume, 0);
    expect(engine.volume, 0);
    await playback.setVolume(4);
    await playback.setQueue([_firstFile]);
    expect(playback.state.volume, 1);
    expect(engine.volume, 1);
  });

  test('playback rate supports the 0.25 step range and stays set', () async {
    for (final rate in playbackRateOptions) {
      await playback.setPlaybackRate(rate);
      expect(playback.state.playbackRate, rate);
      expect(engine.rate, rate);
      expect(formatPlaybackRate(rate), isNotEmpty);
    }

    await playback.setPlaybackRate(0.6);
    expect(playback.state.playbackRate, 0.5);
    expect(engine.rate, 0.5);

    await playback.setPlaybackRate(1.37);
    expect(playback.state.playbackRate, 1.25);
    expect(engine.rate, 1.25);

    await playback.setPlaybackRate(4);
    expect(playback.state.playbackRate, 2.0);
    expect(engine.rate, 2.0);

    await playback.setPlaybackRate(-1);
    expect(playback.state.playbackRate, 0.5);
    expect(engine.rate, 0.5);

    await playback.setPlaybackRate(1.5);
    await playback.setQueue([_firstFile, _secondFile]);
    await playback.next();
    expect(playback.state.playbackRate, 1.5);
    expect(engine.rate, 1.5);

    await expectLater(
      playback.setPlaybackRate(double.nan),
      throwsA(isA<PlaybackException>()),
    );
    expect(playback.state.playbackRate, 1.5);
  });

  test('disposal does not wait for or play a pending download', () async {
    final started = Completer<void>();
    final download = Completer<String>();
    final selection = playback.setQueue([
      PlayableTrack(_first, () {
        started.complete();
        return download.future;
      }),
    ]);
    await started.future;
    await playback.dispose();
    download.complete('/first');
    await selection;

    expect(engine.disposed, isTrue);
    expect(engine.loadedPath, isNull);
    expect(engine.playing, isFalse);
  });

  test(
    'dropping a source preserves current audio and removes its history and queue',
    () async {
      await playback.setQueue([
        _firstFile,
        _otherChatFile,
        _secondFile,
        _thirdFile,
      ], index: 1);
      await playback.seek(const Duration(seconds: 4));
      final audioSession = engine.session;
      await playback.removeTracksWhere(
        (track) => track.chatId == _first.chatId,
      );
      expect(engine.session, audioSession);
      expect(engine.playing, isTrue);
      expect(playback.state.track, _otherChat);
      expect(playback.state.position, const Duration(seconds: 4));
      expect(playback.state.canPrevious, isFalse);
      expect(playback.state.canNext, isFalse);
      expect(playback.state.upcoming, isEmpty);
    },
  );

  test(
    'dropping the playing source stops it without auto-playing another source',
    () async {
      await playback.setQueue([_firstFile, _otherChatFile]);
      await playback.removeTracksWhere(
        (track) => track.chatId == _first.chatId,
      );
      expect(engine.playing, isFalse);
      expect(engine.loadedPath, isNull);
      expect(playback.state.track, _otherChat);
      expect(playback.state.status, PlaybackStatus.stopped);
      await playback.play();
      expect(engine.loadedPath, '/other-chat');
    },
  );
}

const _first = Track(
  chatId: 1,
  messageId: 1,
  title: 'First',
  artist: 'Example',
  duration: Duration(seconds: 30),
);
const _second = Track(
  chatId: 1,
  messageId: 2,
  title: 'Second',
  artist: 'Example',
  duration: Duration(seconds: 30),
);
const _third = Track(
  chatId: 1,
  messageId: 3,
  title: 'Third',
  artist: 'Example',
  duration: Duration(seconds: 30),
);
const _otherChat = Track(
  chatId: 2,
  messageId: 1,
  title: 'Same message ID in another chat',
  artist: 'Example',
  duration: Duration(seconds: 30),
);
final _firstFile = PlayableTrack(_first, () async => '/first');
final _secondFile = PlayableTrack(_second, () async => '/second');
final _thirdFile = PlayableTrack(_third, () async => '/third');
final _otherChatFile = PlayableTrack(_otherChat, () async => '/other-chat');

final class _FakeFocus implements PlaybackFocus {
  final _interruptions = StreamController<PlaybackFocusEvent>.broadcast(
    sync: true,
  );
  bool granted = true;
  int requests = 0;
  int releases = 0;
  Completer<bool>? pending;
  Completer<void>? requested;
  Completer<void>? released;

  @override
  double get duckVolumeFactor => 0.2;

  @override
  Stream<PlaybackFocusEvent> get interruptions => _interruptions.stream;

  @override
  Future<bool> request(bool Function() canStart) async {
    requests++;
    requested?.complete();
    requested = null;
    final result = pending;
    pending = null;
    if (result != null) return result.future;
    return granted;
  }

  @override
  Future<void> abandon() async {
    releases++;
    released?.complete();
    released = null;
  }

  void interrupt() => _interruptions.add(PlaybackFocusEvent.pause);

  void transientInterrupt() =>
      _interruptions.add(PlaybackFocusEvent.transientPause);

  void duck() => _interruptions.add(PlaybackFocusEvent.duck);

  void restore() => _interruptions.add(PlaybackFocusEvent.restore);

  Future<void> close() => _interruptions.close();
}

final class _FakeAudio implements PlaybackRateAudioEngine {
  Duration duration = const Duration(seconds: 10);
  final _events = StreamController<AudioEvent>.broadcast(sync: true);
  String? loadedPath;
  String? rejectPath;
  int? session;
  bool playing = false;
  int playCount = 0;
  bool disposed = false;
  double volume = 1;
  double rate = 1;
  Duration seekCorrection = Duration.zero;
  Completer<void>? seekStarted;
  Completer<Duration?>? _pendingSeek;

  @override
  Stream<AudioEvent> get events => _events.stream;

  @override
  Future<AudioProgress?> open(String localPath, int session) async {
    if (disposed || localPath == rejectPath) throw StateError('Cannot open');
    loadedPath = localPath;
    this.session = session;
    return AudioProgress(session, Duration.zero, duration, true);
  }

  @override
  Future<void> play() async {
    if (loadedPath == null || disposed) throw StateError('No open audio');
    playCount++;
    playing = true;
  }

  @override
  Future<void> pause() async {
    playing = false;
  }

  @override
  Future<void> stop() async {
    playing = false;
    loadedPath = null;
  }

  @override
  Future<Duration?> seek(Duration position) async {
    if (seekStarted case final started?) {
      final pending = _pendingSeek = Completer<Duration?>();
      started.complete();
      return pending.future;
    }
    return position + seekCorrection;
  }

  @override
  void cancelPending() {
    // Simulate a success acknowledgement racing with the cancellation.
    _pendingSeek?.complete(const Duration(seconds: 3));
    _pendingSeek = null;
  }

  @override
  Future<void> setVolume(double value) async {
    volume = value;
  }

  @override
  Future<void> setRate(double value) async {
    rate = value;
  }

  void send(Duration position, int session) {
    _events.add(AudioProgress(session, position, duration, true));
  }

  void complete(int session) => _events.add(AudioEnded(session));

  @override
  Future<void> dispose() async {
    disposed = true;
    await stop();
    await _events.close();
  }
}
