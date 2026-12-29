import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/l10n/generated/app_localizations.dart';
import 'package:sone/src/library.dart';
import 'package:sone/src/platform/android_sleep_timer.dart';
import 'package:sone/src/playback.dart';
import 'package:sone/src/shell/components.dart';
import 'package:sone/src/shell/design.dart';
import 'package:sone/src/shell/model.dart';
import 'package:sone/src/shell/player_view.dart';
import 'package:sone/src/shell/sleep_timer_sheet.dart';
import 'package:sone/src/shell/workspace.dart';

void main() {
  test('formatSleepRemaining formats mm:ss and h:mm:ss cleanly', () {
    expect(formatSleepRemaining(Duration.zero), '00:00');
    expect(formatSleepRemaining(const Duration(seconds: 75)), '01:15');
    expect(formatSleepRemaining(const Duration(minutes: 45)), '45:00');
    expect(
      formatSleepRemaining(const Duration(hours: 1, minutes: 5, seconds: 9)),
      '1:05:09',
    );
  });

  group('End of track & timer races', () {
    test(
      'end-of-track stops cleanly before next track, repeat one, repeat all, and last track, and resets on manual next',
      () async {
        final engine = _ControllableAudioEngine();
        final playback = PlaybackController(engine, advanceOnEnd: true);
        final model = ShellController(playback: playback);
        addTearDown(() async {
          model.dispose();
          await playback.dispose();
        });

        const t1 = Track(
          chatId: 1,
          messageId: 1,
          title: 'First',
          artist: 'A',
          duration: Duration(seconds: 90),
          localPath: '/tmp/a.mp3',
        );
        const t2 = Track(
          chatId: 1,
          messageId: 2,
          title: 'Second',
          artist: 'A',
          duration: Duration(seconds: 90),
          localPath: '/tmp/b.mp3',
        );
        await playback.setQueue([
          PlayableTrack(t1, () async => '/tmp/a.mp3'),
          PlayableTrack(t2, () async => '/tmp/b.mp3'),
        ]);
        expect(playback.state.track?.title, 'First');
        expect(playback.state.status, PlaybackStatus.playing);

        // Arm End of track on First.
        model.setSleepTimerEndOfTrack();
        expect(model.sleepTimerEndOfTrack.value, isTrue);
        expect(playback.stopAfterCurrentTrack, isTrue);

        // Renaming/refreshing metadata on current track must NOT pause or reset timer.
        playback.refreshTrackMetadata(
          const Track(
            chatId: 1,
            messageId: 1,
            title: 'First Renamed',
            artist: 'A',
            duration: Duration(seconds: 90),
            localPath: '/tmp/a.mp3',
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(playback.state.status, PlaybackStatus.playing);
        expect(model.sleepTimerEndOfTrack.value, isTrue);
        expect(playback.state.track?.title, 'First Renamed');

        // Emit AudioEnded: must NOT open Second, must stop and clear End of track!
        engine.emitEnd();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(playback.state.track?.messageId, 1);
        expect(playback.state.status, PlaybackStatus.stopped);
        expect(model.sleepTimerEndOfTrack.value, isFalse);
        expect(playback.stopAfterCurrentTrack, isFalse);
        expect(engine.openedPaths, ['/tmp/a.mp3']);

        // Repeat One must also stop at end of track instead of replaying.
        playback.setRepeat(RepeatMode.one);
        await playback.play();
        model.setSleepTimerEndOfTrack();
        engine.emitEnd();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(playback.state.status, PlaybackStatus.stopped);
        expect(model.sleepTimerEndOfTrack.value, isFalse);

        // Repeat All with single track must also stop at end of track.
        await playback.setQueue([PlayableTrack(t2, () async => '/tmp/b.mp3')]);
        playback.setRepeat(RepeatMode.all);
        model.setSleepTimerEndOfTrack();
        engine.emitEnd();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(playback.state.status, PlaybackStatus.stopped);
        expect(model.sleepTimerEndOfTrack.value, isFalse);

        // Last track with Repeat Off clears End of track too.
        playback.setRepeat(RepeatMode.off);
        await playback.play();
        model.setSleepTimerEndOfTrack();
        engine.emitEnd();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(playback.state.status, PlaybackStatus.stopped);
        expect(model.sleepTimerEndOfTrack.value, isFalse);

        // Manual Next resets End of track and plays Second.
        await playback.setQueue([
          PlayableTrack(t1, () async => '/tmp/a.mp3'),
          PlayableTrack(t2, () async => '/tmp/b.mp3'),
        ]);
        model.setSleepTimerEndOfTrack();
        await playback.next();
        expect(playback.state.track?.messageId, 2);
        expect(playback.state.status, PlaybackStatus.playing);
        expect(model.sleepTimerEndOfTrack.value, isFalse);
      },
    );

    test(
      'end-of-track suppresses crossfade start during final seconds',
      () async {
        final engine = _ControllableAudioEngine();
        final playback = PlaybackController(engine, advanceOnEnd: true);
        final model = ShellController(playback: playback);
        addTearDown(() async {
          model.dispose();
          await playback.dispose();
        });
        playback.setCrossfade(const Duration(seconds: 3));

        const t1 = Track(
          chatId: 1,
          messageId: 1,
          title: 'First',
          artist: 'A',
          duration: Duration(seconds: 30),
          localPath: '/tmp/a.mp3',
        );
        const t2 = Track(
          chatId: 1,
          messageId: 2,
          title: 'Second',
          artist: 'A',
          duration: Duration(seconds: 30),
          localPath: '/tmp/b.mp3',
        );
        await playback.setQueue([
          PlayableTrack(t1, () async => '/tmp/a.mp3'),
          PlayableTrack(t2, () async => '/tmp/b.mp3'),
        ]);

        model.setSleepTimerEndOfTrack();
        engine.emitProgress(
          const Duration(seconds: 28),
          const Duration(seconds: 30),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(engine.crossfadeStarts, 0);
        expect(engine.preparedCount, 0);
      },
    );

    test(
      'countdown deadline pauses cleanly while next track is opening or manual pause is pending',
      () async {
        final engine = _ControllableAudioEngine();
        final playback = PlaybackController(engine, advanceOnEnd: true);
        final model = ShellController(playback: playback);
        addTearDown(() async {
          model.dispose();
          await playback.dispose();
        });

        const t1 = Track(
          chatId: 1,
          messageId: 1,
          title: 'First',
          artist: 'A',
          duration: Duration(seconds: 30),
          localPath: '/tmp/a.mp3',
        );
        const t2 = Track(
          chatId: 1,
          messageId: 2,
          title: 'Second',
          artist: 'A',
          duration: Duration(seconds: 30),
          localPath: '/tmp/b.mp3',
        );

        // 1. Deadline fires while next track's localPath/open is pending.
        final pendingPath = Completer<String>();
        await playback.setQueue([
          PlayableTrack(t1, () async => '/tmp/a.mp3'),
          PlayableTrack(t2, () => pendingPath.future),
        ]);
        final nextFuture = playback.next();
        model.setSleepTimer(const Duration(milliseconds: 50));
        await Future<void>.delayed(const Duration(milliseconds: 1100));
        pendingPath.complete('/tmp/b.mp3');
        await nextFuture;
        expect(playback.state.status, isNot(PlaybackStatus.playing));
        expect(engine.playCalls, 1); // Only initial t1 play, NOT t2!

        // 2. Manual pause in flight when deadline fires must NOT toggle back to play.
        await playback.setQueue([PlayableTrack(t1, () async => '/tmp/a.mp3')]);
        final pauseGate = Completer<void>();
        engine.pauseCompleter = pauseGate;
        final manualPause = playback.pause();
        model.setSleepTimer(const Duration(milliseconds: 50));
        await Future<void>.delayed(const Duration(milliseconds: 1100));
        pauseGate.complete();
        await manualPause;
        expect(playback.state.status, PlaybackStatus.paused);
        expect(
          engine.playCalls,
          2,
        ); // Only t1 initial play from second setQueue.
      },
    );
  });

  testWidgets(
    'sleep timer sheet keeps input above keyboard inset on 320x568 and validates range',
    (tester) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      tester.view.viewPadding = const FakeViewPadding(bottom: 24);
      tester.view.padding = const FakeViewPadding(bottom: 24);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetViewPadding);
      addTearDown(tester.view.resetPadding);
      addTearDown(tester.view.resetViewInsets);

      final playback = PlaybackController(_ControllableAudioEngine());
      final model = ShellController(playback: playback, demo: true);
      addTearDown(() {
        model.dispose();
        unawaited(playback.dispose());
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: buildSoneTheme(),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => unawaited(showSleepTimerSheet(context, model)),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      final hoursInput = find.byKey(const ValueKey('sleep-timer-hours-input'));
      final minutesInput = find.byKey(
        const ValueKey('sleep-timer-minutes-input'),
      );
      final startButton = find.byKey(
        const ValueKey('sleep-timer-custom-start'),
      );
      String fieldText(Finder field) =>
          tester.widget<TextField>(field).controller!.text;

      // Defaults to 30 minutes; step buttons adjust by five minutes.
      expect(fieldText(hoursInput), '0');
      expect(fieldText(minutesInput), '30');
      await tester.tap(find.byIcon(Icons.remove_rounded));
      await tester.pump();
      expect(fieldText(minutesInput), '25');
      await tester.tap(find.byIcon(Icons.add_rounded));
      await tester.tap(find.byIcon(Icons.add_rounded));
      await tester.pump();
      expect(fieldText(minutesInput), '35');

      // Tapping a field selects its value, so typing replaces it immediately.
      await tester.tap(hoursInput);
      await tester.enterText(hoursInput, '1');
      await tester.enterText(minutesInput, '5');
      await tester.pump();
      expect(fieldText(hoursInput), '1');
      expect(fieldText(minutesInput), '5');

      // Simulate digital keyboard (height 300 on 568 -> top y=268).
      await tester.tap(minutesInput);
      await tester.pump();
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      tester.view.padding = FakeViewPadding.zero;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.takeException(), isNull);

      final fieldRect = tester.getRect(hoursInput);
      final startRect = tester.getRect(startButton);
      expect(fieldRect.bottom, lessThanOrEqualTo(268));
      expect(startRect.bottom, lessThanOrEqualTo(268));

      // 0 h 0 m is rejected; decrement clamps at zero and disables Start.
      await tester.enterText(hoursInput, '0');
      await tester.enterText(minutesInput, '0');
      await tester.pump();
      expect(find.text('Time must be greater than 0 H 0 M'), findsOneWidget);
      expect(tester.widget<FilledButton>(startButton).onPressed, isNull);
      expect(
        tester
            .widget<SoneIconButton>(
              find.byKey(const ValueKey('sleep-timer-decrease')),
            )
            .onPressed,
        isNull,
      );

      // Out-of-range field values show validation and disable Start.
      await tester.enterText(minutesInput, '60');
      await tester.pump();
      expect(find.text('Minutes: 0–59'), findsOneWidget);
      expect(tester.widget<FilledButton>(startButton).onPressed, isNull);
      await tester.enterText(hoursInput, '24');
      await tester.enterText(minutesInput, '00');
      await tester.pump();
      expect(find.text('Hours: 0–23'), findsOneWidget);

      // Valid values apply through Start.
      await tester.enterText(hoursInput, '1');
      await tester.enterText(minutesInput, '5');
      await tester.pump();
      expect(tester.widget<FilledButton>(startButton).onPressed, isNotNull);
      await tester.tap(startButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        model.sleepTimerRemaining.value,
        const Duration(hours: 1, minutes: 5),
      );
      model.cancelSleepTimer();
    },
  );

  group('SleepTimerNotifier integration', () {
    test(
      'syncs countdown, end-of-track, cancel, and notification cancel action',
      () async {
        final engine = _ControllableAudioEngine();
        final playback = PlaybackController(engine, advanceOnEnd: true);
        final notifier = _FakeSleepTimerNotifier();
        final model = ShellController(
          playback: playback,
          sleepTimerNotifier: notifier,
        );
        var modelDisposed = false;
        addTearDown(() async {
          if (!modelDisposed) model.dispose();
          await playback.dispose();
        });

        await playback.setQueue([
          PlayableTrack(
            const Track(
              chatId: 1,
              messageId: 1,
              title: 'First',
              artist: 'A',
              duration: Duration(seconds: 90),
              localPath: '/tmp/a.mp3',
            ),
            () async => '/tmp/a.mp3',
          ),
          PlayableTrack(
            const Track(
              chatId: 1,
              messageId: 2,
              title: 'Second',
              artist: 'A',
              duration: Duration(seconds: 90),
              localPath: '/tmp/b.mp3',
            ),
            () async => '/tmp/b.mp3',
          ),
        ]);

        model.setSleepTimer(const Duration(minutes: 10));
        expect(
          notifier.events.last,
          'countdown:Sleep timer:Stops at {time}:Cancel',
        );

        model.setSleepTimerNotificationStrings(
          const SleepTimerNotificationStrings(
            title: 'Таймер сна',
            countdownBody: 'Остановится в {time}',
            endOfTrackBody: 'Остановится после текущего трека',
            cancelLabel: 'Отменить',
          ),
        );
        expect(
          notifier.events.last,
          'countdown:Таймер сна:Остановится в {time}:Отменить',
        );

        notifier.triggerCancel();
        expect(model.hasSleepTimer, isFalse);
        expect(notifier.events.last, 'cancel');

        model.setSleepTimerEndOfTrack();
        expect(
          notifier.events.last,
          'endOfTrack:Таймер сна:Остановится после текущего трека:Отменить',
        );

        await playback.next();
        expect(model.hasSleepTimer, isFalse);
        expect(notifier.events.last, 'cancel');

        model.setSleepTimer(const Duration(minutes: 5));
        modelDisposed = true;
        model.dispose();
        expect(notifier.events.last, 'cancel');
        expect(notifier.hasHandlers, isFalse);
      },
    );

    testWidgets(
      'notification tap opens phone player once without duplicating sheets',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final engine = _ControllableAudioEngine();
        final playback = PlaybackController(engine);
        final notifier = _FakeSleepTimerNotifier();

        await tester.pumpWidget(
          SoneApp(playback: playback, demo: true, sleepTimerNotifier: notifier),
        );
        await tester.pumpAndSettle();

        expect(find.byType(NowPlayingPage), findsNothing);
        notifier.triggerOpenPlayer();
        await tester.pumpAndSettle();
        expect(find.byType(NowPlayingPage), findsOneWidget);

        notifier.triggerOpenPlayer();
        await tester.pumpAndSettle();
        expect(find.byType(NowPlayingPage), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        expect(notifier.disposed, isTrue);
      },
    );
  });
}

final class _FakeSleepTimerNotifier implements SleepTimerNotifier {
  final events = <String>[];
  VoidCallback? _onCancel;
  VoidCallback? _onOpenPlayer;
  bool disposed = false;

  bool get hasHandlers => _onCancel != null || _onOpenPlayer != null;

  void triggerCancel() => _onCancel?.call();
  void triggerOpenPlayer() => _onOpenPlayer?.call();

  @override
  void setHandlers({
    VoidCallback? onCancelRequested,
    VoidCallback? onOpenPlayerRequested,
  }) {
    _onCancel = onCancelRequested;
    _onOpenPlayer = onOpenPlayerRequested;
  }

  @override
  Future<void> showCountdown({
    required DateTime deadline,
    required String title,
    required String body,
    required String cancelLabel,
  }) async {
    events.add('countdown:$title:$body:$cancelLabel');
  }

  @override
  Future<void> showEndOfTrack({
    required String title,
    required String body,
    required String cancelLabel,
  }) async {
    events.add('endOfTrack:$title:$body:$cancelLabel');
  }

  @override
  Future<void> cancel() async {
    events.add('cancel');
  }

  @override
  void dispose() {
    disposed = true;
  }
}

final class _ControllableAudioEngine implements CrossfadeAudioEngine {
  final _events = StreamController<AudioEvent>.broadcast();
  int _session = 0;
  final openedPaths = <String>[];
  int playCalls = 0;
  int preparedCount = 0;
  int crossfadeStarts = 0;
  Completer<void>? pauseCompleter;

  void emitEnd() => _events.add(AudioEnded(_session));

  void emitProgress(Duration pos, Duration dur) =>
      _events.add(AudioProgress(_session, pos, dur, true));

  @override
  Stream<AudioEvent> get events => _events.stream;

  @override
  void cancelPending() {}

  @override
  Future<void> cancelCrossfade() async {}

  @override
  Future<void> cancelPrepared() async {}

  @override
  Future<void> dispose() => _events.close();

  @override
  Future<AudioProgress?> open(String localPath, int session) async {
    _session = session;
    openedPaths.add(localPath);
    return AudioProgress(
      session,
      Duration.zero,
      const Duration(seconds: 30),
      true,
    );
  }

  @override
  Future<void> pause() async {
    await pauseCompleter?.future;
  }

  @override
  Future<void> play() async {
    playCalls++;
  }

  @override
  Future<bool> prepareNext(String localPath) async {
    preparedCount++;
    return true;
  }

  @override
  Future<Duration?> seek(Duration position) async => position;

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<bool> startCrossfade(
    String localPath,
    int nextSession,
    Duration duration,
  ) async {
    crossfadeStarts++;
    return true;
  }

  @override
  Future<void> stop() async {}
}
