import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/playback.dart';
import 'package:sone/src/shell/demo_audio.dart';
import 'package:sone/src/shell/library_view.dart';
import 'package:sone/src/shell/workspace.dart';

void main() {
  test('normalizeUiScale clamps to [0.7, 2.0] and rounds to 10% steps', () {
    expect(normalizeUiScale(double.nan), 1.0);
    expect(normalizeUiScale(0.2), 0.7);
    expect(normalizeUiScale(0.74), 0.7);
    expect(normalizeUiScale(1.0 + 0.1 + 0.1), 1.2);
    expect(normalizeUiScale(2.5), 2.0);
  });

  testWidgets(
    'slider value indicators measure against outer window size when zoomed',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        SoneApp(
          demo: true,
          playback: PlaybackController(DemoAudioEngine(), advanceOnEnd: true),
        ),
      );
      await tester.pumpAndSettle();

      final model = tester.widget<LibraryView>(find.byType(LibraryView)).model;
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      for (var i = 0; i < 5; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.equal);
      }
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(model.uiScale.value, 1.5);

      final sliders = find.byType(Slider).evaluate().toList();
      expect(sliders, isNotEmpty);
      for (final slider in sliders) {
        expect(MediaQuery.sizeOf(slider), const Size(1280, 800));
      }

      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets(
    'desktop zoom shortcuts, wheel, bounds, and badge work',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        SoneApp(
          demo: true,
          playback: PlaybackController(DemoAudioEngine(), advanceOnEnd: true),
        ),
      );
      await tester.pumpAndSettle();

      final model = tester.widget<LibraryView>(find.byType(LibraryView)).model;
      expect(model.uiScale.value, 1.0);

      // Ctrl + = zooms in to 110% and displays the badge.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.equal);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(model.uiScale.value, 1.1);
      expect(find.text('110%'), findsOneWidget);
      final badgeOpacity = tester.widget<AnimatedOpacity>(
        find.ancestor(
          of: find.byKey(const ValueKey('desktop_zoom_badge')),
          matching: find.byType(AnimatedOpacity),
        ),
      );
      expect(badgeOpacity.opacity, 1.0);

      // Ctrl + Shift + = also zooms in to 120%.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.equal);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(model.uiScale.value, 1.2);
      expect(find.text('120%'), findsOneWidget);

      // Ctrl + mouse wheel scroll up zooms in to 130%.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      tester.binding.handlePointerEvent(
        const PointerScrollEvent(
          position: Offset(640, 400),
          scrollDelta: Offset(0, -120),
        ),
      );
      await tester.pump();
      expect(model.uiScale.value, 1.3);
      expect(find.text('130%'), findsOneWidget);

      // Ctrl + mouse wheel scroll down zooms out to 120%.
      tester.binding.handlePointerEvent(
        const PointerScrollEvent(
          position: Offset(640, 400),
          scrollDelta: Offset(0, 120),
        ),
      );
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(model.uiScale.value, 1.2);
      expect(find.text('120%'), findsOneWidget);

      // Ctrl + 0 resets zoom to 100%.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit0);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(model.uiScale.value, 1.0);
      expect(find.text('100%'), findsOneWidget);

      // Badge fades out after ~1.1s.
      await tester.pump(const Duration(milliseconds: 1200));
      await tester.pumpAndSettle();
      final hiddenOpacity = tester.widget<AnimatedOpacity>(
        find.ancestor(
          of: find.byKey(const ValueKey('desktop_zoom_badge')),
          matching: find.byType(AnimatedOpacity),
        ),
      );
      expect(hiddenOpacity.opacity, 0.0);

      // Bounds clamp at 70% (-30%) and 200% (+100%).
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      for (var i = 0; i < 6; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.minus);
      }
      await tester.pump();
      expect(model.uiScale.value, 0.7);
      expect(find.text('70%'), findsOneWidget);

      for (var i = 0; i < 20; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.numpadAdd);
      }
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(model.uiScale.value, 2.0);
      expect(find.text('200%'), findsOneWidget);

      // Flush the pending badge auto-hide timer.
      await tester.pump(const Duration(milliseconds: 1200));
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );
}
