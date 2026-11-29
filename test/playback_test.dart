import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/library.dart';
import 'package:sone/src/playback.dart';

void main() {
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

  test('shuffle reorders only upcoming tracks and drives next', () async {
    await playback.setQueue(
      [_firstFile, _secondFile, _thirdFile, _otherChatFile],
      index: 1,
      play: false,
    );
    final session = engine.session;
    playback.setShuffle(true);
    final order = playback.state.upcoming;
    expect(playback.state.shuffle, isTrue);
    expect(order, unorderedEquals([_third, _otherChat]));
    expect(playback.state.track, _second);
    expect(engine.session, session);
    playback.setShuffle(false);
    expect(playback.state.shuffle, isFalse);
    expect(playback.state.upcoming, same(order));
    await playback.next();
    expect(playback.state.track, order.first);
    await playback.previous();
    expect(playback.state.track, _second);
    await playback.previous();
    expect(playback.state.track, _first);
  });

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
    final restarted = playback.changes.firstWhere(
      (state) =>
          state.track == _second && state.status == PlaybackStatus.playing,
    );
    engine.complete(secondSession);
    await restarted;
    expect(engine.session, isNot(secondSession));
    expect(playback.state.canNext, isFalse);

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

final class _FakeAudio implements AudioEngine {
  static const _duration = Duration(seconds: 10);
  final _events = StreamController<AudioEvent>.broadcast(sync: true);
  String? loadedPath;
  String? rejectPath;
  int? session;
  bool playing = false;
  bool disposed = false;
  double volume = 1;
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
    return AudioProgress(session, Duration.zero, _duration, true);
  }

  @override
  Future<void> play() async {
    if (loadedPath == null || disposed) throw StateError('No open audio');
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

  void send(Duration position, int session) {
    _events.add(AudioProgress(session, position, _duration, true));
  }

  void complete(int session) => _events.add(AudioEnded(session));

  @override
  Future<void> dispose() async {
    disposed = true;
    await stop();
    await _events.close();
  }
}
