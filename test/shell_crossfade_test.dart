import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/playback.dart';
import 'package:sone/src/shell/workspace.dart';

Future<String?> _loadVisualFonts() async {
  const candidates = [
    ('/usr/share/fonts/noto/NotoSans-Regular.ttf', 'NotoSans'),
    ('/usr/share/fonts/noto/NotoSans-Bold.ttf', 'NotoSans'),
    ('/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf', 'NotoSans'),
    ('/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf', 'DejaVuSans'),
  ];
  String? family;
  final files = <File>[];
  for (final (path, name) in candidates) {
    final file = File(path);
    if (file.existsSync()) {
      family ??= name;
      if (name == family) files.add(file);
    }
  }
  if (family != null) {
    for (final loadAs in {family, 'Roboto'}) {
      final loader = FontLoader(loadAs);
      for (final file in files) {
        loader.addFont(
          Future.value(ByteData.sublistView(file.readAsBytesSync())),
        );
      }
      await loader.load();
    }
  }

  var dir = File(Platform.resolvedExecutable).parent;
  File? iconFont;
  for (var i = 0; i < 6; i++) {
    for (final rel in const [
      'material_fonts/MaterialIcons-Regular.otf',
      'artifacts/material_fonts/MaterialIcons-Regular.otf',
    ]) {
      final candidate = File('${dir.path}/$rel');
      if (candidate.existsSync()) {
        iconFont = candidate;
        break;
      }
    }
    if (iconFont != null) break;
    dir = dir.parent;
  }
  if (iconFont != null) {
    final iconLoader = FontLoader('MaterialIcons');
    iconLoader.addFont(
      Future.value(ByteData.sublistView(iconFont.readAsBytesSync())),
    );
    await iconLoader.load();
  }
  return family;
}

void main() {
  String? fontFamily;
  setUpAll(() async {
    fontFamily = await _loadVisualFonts();
  });

  Future<void> saveCapture(
    WidgetTester tester,
    Key boundaryKey,
    String fileName,
  ) async {
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(boundaryKey),
    );
    await tester.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: 2.0);
      try {
        final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
        final outDir = Directory('test_data/screenshots')
          ..createSync(recursive: true);
        File(
          '${outDir.path}/$fileName',
        ).writeAsBytesSync(data.buffer.asUint8List());
      } finally {
        image.dispose();
      }
    });
  }

  Widget wrapSone({
    required Key captureKey,
    required PlaybackController playback,
    LocalLibraryController? localLibrary,
    bool demo = false,
  }) => RepaintBoundary(
    key: captureKey,
    child: DefaultTextStyle.merge(
      style: fontFamily == null ? null : TextStyle(fontFamily: fontFamily),
      child: SoneApp(
        playback: playback,
        localLibrary: localLibrary,
        demo: demo,
      ),
    ),
  );

  testWidgets(
    'crossfade settings persist, toggle, and sync to PlaybackController',
    (tester) async {
      tester.binding.platformDispatcher.localeTestValue = const Locale('ru');
      tester.binding.platformDispatcher.localesTestValue = const [Locale('ru')];
      addTearDown(() {
        tester.binding.platformDispatcher.clearLocaleTestValue();
        tester.binding.platformDispatcher.clearLocalesTestValue();
      });
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final dir = Directory.systemTemp.createTempSync('sone_crossfade_ui_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dbPath = '${dir.path}/local.sqlite';
      final local = LocalLibraryController.openSync(databasePath: dbPath);

      final playback = PlaybackController(_FakeAudioEngine());
      const captureKey = ValueKey('crossfade-persist-capture');
      await tester.pumpWidget(
        wrapSone(
          captureKey: captureKey,
          playback: playback,
          localLibrary: local,
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Настройки'));
      await tester.pumpAndSettle();

      final switchFinder = find.byKey(const ValueKey('crossfade-switch'));
      final sliderFinder = find.byKey(
        const ValueKey('crossfade-duration-slider'),
      );
      await tester.ensureVisible(switchFinder);
      await tester.pumpAndSettle();

      expect(tester.widget<Switch>(switchFinder).value, isFalse);
      expect(tester.widget<Slider>(sliderFinder).value, 3.0);
      expect(tester.widget<Slider>(sliderFinder).onChanged, isNull);
      expect(playback.crossfadeDuration, Duration.zero);

      // Enable crossfade -> slider becomes active at default 3s.
      await tester.tap(switchFinder);
      await tester.pumpAndSettle();
      await tester.ensureVisible(sliderFinder);
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(switchFinder).value, isTrue);
      expect(tester.widget<Slider>(sliderFinder).onChanged, isNotNull);
      expect(playback.crossfadeDuration, const Duration(seconds: 3));
      expect(
        local.crossfadePrefs,
        const CrossfadePrefs(enabled: true, durationSeconds: 3),
      );

      // Drag slider to 5 seconds (max=6, min=1 -> 4/5 of track width).
      final sliderBox = tester.getRect(sliderFinder);
      await tester.tapAt(
        Offset(sliderBox.left + sliderBox.width * 0.78, sliderBox.center.dy),
      );
      await tester.pumpAndSettle();
      expect(tester.widget<Slider>(sliderFinder).value, 5.0);
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey('crossfade-duration-value')),
            )
            .data,
        '5 с',
      );
      expect(playback.crossfadeDuration, const Duration(seconds: 5));
      expect(
        local.crossfadePrefs,
        const CrossfadePrefs(enabled: true, durationSeconds: 5),
      );

      // Disable crossfade -> preserves durationSeconds=5 in prefs while controller gets Duration.zero.
      await tester.ensureVisible(switchFinder);
      await tester.pumpAndSettle();
      await tester.tap(switchFinder);
      await tester.pumpAndSettle();
      expect(playback.crossfadeDuration, Duration.zero);
      expect(
        local.crossfadePrefs,
        const CrossfadePrefs(enabled: false, durationSeconds: 5),
      );

      // Reopen database and verify persisted state restores to PlaybackController.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(local.close);

      final reopened = LocalLibraryController.openSync(databasePath: dbPath);
      await tester.runAsync(
        () => reopened.setCrossfadePrefs(
          const CrossfadePrefs(enabled: true, durationSeconds: 4),
        ),
      );
      final playback2 = PlaybackController(_FakeAudioEngine());
      await tester.pumpWidget(
        wrapSone(
          captureKey: const ValueKey('crossfade-reopen-capture'),
          playback: playback2,
          localLibrary: reopened,
        ),
      );
      await tester.pumpAndSettle();
      expect(playback2.crossfadeDuration, const Duration(seconds: 4));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(reopened.close);
    },
  );

  testWidgets('captures desktop screenshots of crossfade settings', (
    tester,
  ) async {
    tester.binding.platformDispatcher.localeTestValue = const Locale('ru');
    tester.binding.platformDispatcher.localesTestValue = const [Locale('ru')];
    addTearDown(() {
      tester.binding.platformDispatcher.clearLocaleTestValue();
      tester.binding.platformDispatcher.clearLocalesTestValue();
    });

    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const desktopKey = ValueKey('crossfade-desktop-capture');
    final desktopPlayback = PlaybackController(_FakeAudioEngine());
    await tester.pumpWidget(
      wrapSone(captureKey: desktopKey, playback: desktopPlayback, demo: true),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Настройки'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.byKey(const ValueKey('crossfade-duration-slider')),
    );
    await tester.ensureVisible(find.text('Воспроизведение'));
    await tester.pumpAndSettle();
    await saveCapture(tester, desktopKey, 'crossfade-settings-desktop-off.png');

    await tester.tap(find.byKey(const ValueKey('crossfade-switch')));
    await tester.pumpAndSettle();
    final sliderBox = tester.getRect(
      find.byKey(const ValueKey('crossfade-duration-slider')),
    );
    await tester.tapAt(
      Offset(sliderBox.left + sliderBox.width * 0.60, sliderBox.center.dy),
    );
    await tester.pumpAndSettle();
    await saveCapture(tester, desktopKey, 'crossfade-settings-desktop-on.png');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('captures phone screenshot of crossfade settings', (
    tester,
  ) async {
    tester.binding.platformDispatcher.localeTestValue = const Locale('ru');
    tester.binding.platformDispatcher.localesTestValue = const [Locale('ru')];
    addTearDown(() {
      tester.binding.platformDispatcher.clearLocaleTestValue();
      tester.binding.platformDispatcher.clearLocalesTestValue();
    });

    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const phoneKey = ValueKey('crossfade-phone-capture');
    final phonePlayback = PlaybackController(_FakeAudioEngine());
    await tester.pumpWidget(
      wrapSone(captureKey: phoneKey, playback: phonePlayback, demo: true),
    );
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));

    await tester.tap(find.text('Настройки'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.ensureVisible(
      find.byKey(const ValueKey('crossfade-duration-slider')),
    );
    await tester.ensureVisible(find.text('Воспроизведение'));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.tap(find.byKey(const ValueKey('crossfade-switch')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      tester
          .widget<Switch>(find.byKey(const ValueKey('crossfade-switch')))
          .value,
      isTrue,
    );
    await saveCapture(tester, phoneKey, 'crossfade-settings-phone.png');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}

final class _FakeAudioEngine implements AudioEngine {
  final _events = StreamController<AudioEvent>.broadcast(sync: true);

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
  void cancelPending() {}

  @override
  Future<void> dispose() => _events.close();
}
