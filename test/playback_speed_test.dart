import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/playback.dart';
import 'package:sone/src/playback_rate.dart';
import 'package:sone/src/shell/playback_speed_sheet.dart';
import 'package:sone/src/shell/player_view.dart';
import 'package:sone/src/shell/workspace.dart';

void main() {
  test('normalizes and formats playback speeds in 0.25 steps', () {
    expect(playbackRateOptions, [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]);
    expect(normalizePlaybackRate(0.6), 0.5);
    expect(normalizePlaybackRate(1.37), 1.25);
    expect(normalizePlaybackRate(4), 2.0);
    expect(normalizePlaybackRate(-1), 0.5);
    expect(normalizePlaybackRate(double.nan), 1.0);
    expect(formatPlaybackRate(0.5), '0.5×');
    expect(formatPlaybackRate(0.75), '0.75×');
    expect(formatPlaybackRate(1.0), '1×');
    expect(formatPlaybackRate(1.25), '1.25×');
    expect(formatPlaybackRate(1.5), '1.5×');
    expect(formatPlaybackRate(2.0), '2×');
  });

  test('persists playback rate across LocalLibraryController reopen', () async {
    final dir = Directory.systemTemp.createTempSync('sone_speed_db_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final dbPath = '${dir.path}/local.sqlite';

    final first = LocalLibraryController.openSync(databasePath: dbPath);
    expect(first.playbackRate, 1.0);
    await first.setPlaybackRate(1.5);
    await first.close();

    final reopened = LocalLibraryController.openSync(databasePath: dbPath);
    addTearDown(reopened.close);
    expect(reopened.playbackRate, 1.5);
  });

  testWidgets('desktop speed menu applies and persists the selected speed', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final dir = Directory.systemTemp.createTempSync('sone_speed_desktop_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final dbPath = '${dir.path}/local.sqlite';
    final local = LocalLibraryController.openSync(databasePath: dbPath);
    final engine = _FakeRateAudio();
    final playback = PlaybackController(engine);

    await tester.pumpWidget(
      SoneApp(playback: playback, localLibrary: local, demo: true),
    );
    await tester.pumpAndSettle();

    final button = find.byKey(const ValueKey('desktop-speed-button'));
    expect(button, findsOneWidget);
    expect(
      find.descendant(of: button, matching: find.text('1×')),
      findsOneWidget,
    );

    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(find.byKey(playbackRateOptionKey(1.5)), findsOneWidget);
    await tester.tap(find.byKey(playbackRateOptionKey(1.5)));
    await tester.pumpAndSettle();

    expect(playback.state.playbackRate, 1.5);
    expect(engine.rate, 1.5);
    expect(local.playbackRate, 1.5);
    expect(
      find.descendant(of: button, matching: find.text('1.5×')),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.runAsync(local.close);
    unawaited(playback.dispose());
    await tester.pump();

    final reopened = LocalLibraryController.openSync(databasePath: dbPath);
    expect(reopened.playbackRate, 1.5);
    final reopenedEngine = _FakeRateAudio();
    final reopenedPlayback = PlaybackController(reopenedEngine);
    await tester.pumpWidget(
      SoneApp(playback: reopenedPlayback, localLibrary: reopened, demo: true),
    );
    await tester.pumpAndSettle();

    expect(reopenedPlayback.state.playbackRate, 1.5);
    expect(reopenedEngine.rate, 1.5);
    expect(
      find.descendant(of: button, matching: find.text('1.5×')),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.runAsync(reopened.close);
    unawaited(reopenedPlayback.dispose());
    await tester.pump();
  });

  testWidgets('phone speed sheet applies a selected speed', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final engine = _FakeRateAudio();
    final playback = PlaybackController(engine);
    await tester.pumpWidget(SoneApp(playback: playback, demo: true));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));

    await tester.tap(find.byType(MiniPlayer));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(milliseconds: 350));

    final button = find.byKey(const ValueKey('phone-speed-button'));
    expect(button, findsOneWidget);
    expect(
      find.descendant(of: button, matching: find.text('1×')),
      findsOneWidget,
    );
    await tester.ensureVisible(button);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(button, warnIfMissed: false);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(find.text('Playback speed'), findsOneWidget);
    final option = find.byKey(playbackRateOptionKey(0.75));
    expect(option, findsOneWidget);
    await tester.ensureVisible(option);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(option, warnIfMissed: false);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(playback.state.playbackRate, 0.75);
    expect(engine.rate, 0.75);
    expect(find.text('Playback speed'), findsNothing);
    expect(
      find.descendant(of: button, matching: find.text('0.75×')),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    unawaited(playback.dispose());
    await tester.pump();
  });
}

final class _FakeRateAudio implements PlaybackRateAudioEngine {
  final _events = StreamController<AudioEvent>.broadcast(sync: true);
  double rate = 1;

  @override
  Stream<AudioEvent> get events => _events.stream;

  @override
  Future<AudioProgress?> open(String localPath, int session) async =>
      AudioProgress(session, Duration.zero, const Duration(minutes: 3), true);

  @override
  Future<void> play() async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> stop() async {}

  @override
  Future<Duration?> seek(Duration position) async => position;

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setRate(double value) async {
    rate = value;
  }

  @override
  void cancelPending() {}

  @override
  Future<void> dispose() async {
    await _events.close();
  }
}
