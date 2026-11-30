import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/playback.dart';
import 'package:sone/src/shell/demo_audio.dart';
import 'package:sone/src/shell/library_view.dart';
import 'package:sone/src/shell/workspace.dart';

void main() {
  testWidgets('track row press feedback starts on pointer down', (
    tester,
  ) async {
    _usePhoneSize(tester);
    final playback = PlaybackController(DemoAudioEngine(), advanceOnEnd: true);
    await tester.pumpWidget(SoneApp(demo: true, playback: playback));
    await tester.pumpAndSettle();

    final row = find.byType(LibraryTrackRow).first;
    final overlay = find.descendant(
      of: row,
      matching: find.byKey(const ValueKey('library-row-press')),
    );
    expect(overlay, findsOneWidget);

    double overlayAlpha() {
      final box = tester.widget<DecoratedBox>(
        find.descendant(of: overlay, matching: find.byType(DecoratedBox)).first,
      );
      return ((box.decoration as BoxDecoration).color ?? Colors.transparent).a;
    }

    expect(overlayAlpha(), 0);
    final gesture = await tester.startGesture(tester.getCenter(row));

    // The tint must react on the first frame: waiting for the scrollable's
    // 100 ms tap deadline is what made the row feel late on a phone.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(overlayAlpha(), greaterThan(0));

    await gesture.cancel();
    await tester.pumpAndSettle();
    expect(overlayAlpha(), 0);

    // Releasing the pointer still activates the row. Playback ticks the demo
    // engine, so settle the state instead of waiting for an idle frame.
    final track = tester.widget<LibraryTrackRow>(row).track;
    await tester.tap(row);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(playback.state.track?.title, track.title);

    await tester.pumpWidget(const SizedBox.shrink());
    unawaited(playback.dispose());
    await tester.pump();
  });

  testWidgets('scrolling clears a pressed row', (tester) async {
    _usePhoneSize(tester);
    final playback = PlaybackController(DemoAudioEngine(), advanceOnEnd: true);
    await tester.pumpWidget(SoneApp(demo: true, playback: playback));
    await tester.pumpAndSettle();

    final row = find.byType(LibraryTrackRow).first;
    final overlay = find.descendant(
      of: row,
      matching: find.byKey(const ValueKey('library-row-press')),
    );
    double overlayAlpha() {
      final box = tester.widget<DecoratedBox>(
        find.descendant(of: overlay, matching: find.byType(DecoratedBox)).first,
      );
      return ((box.decoration as BoxDecoration).color ?? Colors.transparent).a;
    }

    final pressedTitle = tester.widget<LibraryTrackRow>(row).track.title;
    final gesture = await tester.startGesture(tester.getCenter(row));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(overlayAlpha(), greaterThan(0));

    await gesture.moveBy(const Offset(0, -40));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(overlayAlpha(), 0);

    await gesture.up();
    await tester.pumpAndSettle();
    expect(playback.state.track?.title, isNot(pressedTitle));

    await tester.pumpWidget(const SizedBox.shrink());
    unawaited(playback.dispose());
    await tester.pump();
  });
}

void _usePhoneSize(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}
