import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/l10n/generated/app_localizations.dart';
import 'package:sone/src/playback.dart';
import 'package:sone/src/shell/demo_audio.dart';
import 'package:sone/src/shell/design.dart';
import 'package:sone/src/shell/model.dart';
import 'package:sone/src/shell/player_view.dart';
import 'package:sone/src/shell/sleep_timer_sheet.dart';

Widget _wrap(Widget child) => MaterialApp(
  locale: const Locale('ru'),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  theme: buildSoneTheme(),
  home: Scaffold(body: child),
);

void main() {
  testWidgets(
    'desktop player bar never overflows or squishes volume across widths',
    (tester) async {
      final playback = PlaybackController(DemoAudioEngine());
      final model = ShellController(playback: playback, demo: true);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(() {
        model.dispose();
        unawaited(playback.dispose());
      });

      const widths = [
        680.0,
        760.0,
        860.0,
        960.0,
        1024.0,
        1100.0,
        1171.0,
        1172.0,
        1280.0,
        1440.0,
      ];
      for (final width in widths) {
        tester.view.physicalSize = Size(width, 720);
        tester.view.devicePixelRatio = 1;

        await tester.pumpWidget(
          _wrap(
            Align(
              alignment: Alignment.bottomCenter,
              child: DesktopPlayerBar(
                model: model,
                queueVisible: false,
                panelTab: NowPlayingPanelTab.queue,
                onShowQueue: () {},
                onShowLyrics: () {},
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull, reason: 'width=$width');

        final compactFinder = find.byKey(
          const ValueKey('desktop-compact-volume-button'),
        );
        if (width - 32 < 1140) {
          expect(compactFinder, findsOneWidget, reason: 'width=$width');
        } else {
          expect(compactFinder, findsNothing, reason: 'width=$width');
          final sliderBox = tester.getSize(find.byType(Slider).last);
          expect(
            sliderBox.width,
            greaterThanOrEqualTo(60),
            reason: 'volume slider squished at width=$width',
          );
        }
      }
    },
  );

  testWidgets(
    'mobile sleep timer sheet renders cleanly across narrow and standard phones',
    (tester) async {
      final playback = PlaybackController(DemoAudioEngine());
      final model = ShellController(playback: playback, demo: true);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(() {
        model.dispose();
        unawaited(playback.dispose());
      });

      for (final width in [320.0, 360.0, 412.0]) {
        tester.view.physicalSize = Size(width, 780);
        tester.view.devicePixelRatio = 1;

        await tester.pumpWidget(
          _wrap(
            Builder(
              builder: (context) => TextButton(
                onPressed: () => unawaited(showSleepTimerSheet(context, model)),
                child: const Text('open'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: 'width=$width');

        await tester.tap(
          find.byKey(const ValueKey('sleep-timer-custom-start')),
        );
        await tester.pumpAndSettle();
        expect(model.sleepTimerRemaining.value, isNotNull);
        model.cancelSleepTimer();
      }
    },
  );

  testWidgets(
    'NowPlayingPage fits 400x300 (800x600 at 200% zoom) and large text scales without overflow',
    (tester) async {
      final playback = PlaybackController(DemoAudioEngine());
      final model = ShellController(playback: playback, demo: true);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(() {
        model.dispose();
        unawaited(playback.dispose());
      });

      final cases = <({Size size, double scale, String label})>[
        (size: const Size(400, 300), scale: 1.0, label: '400x300'),
        (size: const Size(360, 800), scale: 1.5, label: '360x800@1.5x'),
        (size: const Size(390, 840), scale: 2.0, label: '390x840@2.0x'),
      ];

      for (final c in cases) {
        tester.view.physicalSize = c.size;
        tester.view.devicePixelRatio = 1;

        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('ru'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            theme: buildSoneTheme(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: TextScaler.linear(c.scale)),
              child: child!,
            ),
            home: NowPlayingPage(model: model),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: c.label);

        final timerFinder = find.byKey(
          const ValueKey('phone-sleep-timer-button'),
        );
        expect(timerFinder, findsOneWidget, reason: c.label);
        expect(
          tester.getRect(timerFinder).bottom,
          lessThanOrEqualTo(c.size.height),
          reason: '${c.label} sleep timer clipped off bottom',
        );
      }
    },
  );
}
