import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/equalizer.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/playback.dart';
import 'package:sone/src/shell/player_view.dart';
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
    'desktop EQ shows 10 bands, manages presets, and persists custom presets',
    (tester) async {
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

      final dir = Directory.systemTemp.createTempSync('sone_eq_desktop_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dbPath = '${dir.path}/local.sqlite';
      final local = LocalLibraryController.openSync(databasePath: dbPath);

      final engine = _FakeEqAudioEngine();
      final playback = PlaybackController(engine);
      const captureKey = ValueKey('eq-desktop-capture');
      await tester.pumpWidget(
        wrapSone(
          captureKey: captureKey,
          playback: playback,
          localLibrary: local,
          demo: true,
        ),
      );
      await tester.pumpAndSettle();

      // Open EQ from desktop player bar.
      await tester.tap(
        find.byKey(const ValueKey('desktop-eq-button')),
        warnIfMissed: false,
      );
      await tester.pumpAndSettle();

      // Wide desktop renders 10 bands, initially disabled.
      for (var i = 0; i < 10; i++) {
        expect(find.byKey(ValueKey('eq-band-col-10-$i')), findsOneWidget);
      }
      expect(find.byKey(const ValueKey('eq-band-col-5-0')), findsNothing);
      expect(
        tester
            .widget<Switch>(find.byKey(const ValueKey('eq-enable-switch')))
            .value,
        isFalse,
      );
      expect(
        tester
            .widget<Slider>(find.byKey(const ValueKey('eq-band-slider-0')))
            .onChanged,
        isNull,
      );

      // Enable EQ and select Rock preset.
      await tester.tap(find.byKey(const ValueKey('eq-enable-switch')));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<Slider>(find.byKey(const ValueKey('eq-band-slider-0')))
            .onChanged,
        isNotNull,
      );

      await tester.tap(find.byKey(const ValueKey('eq-preset-rock')));
      await tester.pumpAndSettle();
      expect(playback.equalizer.presetId, 'rock');
      expect(playback.equalizer.enabled, isTrue);
      expect(engine.lastPrefs, playback.equalizer);

      // Save as custom preset.
      await tester.tap(find.byKey(const ValueKey('eq-save-preset-button')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('eq-preset-name-field')),
        'Мои наушники',
      );
      await tester.tap(find.byKey(const ValueKey('eq-preset-save-confirm')));
      await tester.pumpAndSettle();

      expect(local.equalizerPrefs.customPresets.length, 1);
      final customId = local.equalizerPrefs.customPresets.single.id;
      expect(find.byKey(ValueKey('eq-preset-$customId')), findsOneWidget);
      expect(find.text('Мои наушники'), findsOneWidget);

      await saveCapture(tester, captureKey, 'equalizer-desktop.png');

      // Delete custom preset chip removes it from UI and persisted prefs.
      await tester.tap(find.byKey(ValueKey('eq-preset-$customId-delete')));
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('eq-preset-$customId')), findsNothing);
      expect(local.equalizerPrefs.customPresets, isEmpty);

      // Save another preset to verify reopen restoration.
      await tester.tap(find.byKey(const ValueKey('eq-preset-bass')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('eq-save-preset-button')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('eq-preset-name-field')),
        'Вечер',
      );
      await tester.tap(find.byKey(const ValueKey('eq-preset-save-confirm')));
      await tester.pumpAndSettle();

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(local.close);

      final reopened = LocalLibraryController.openSync(databasePath: dbPath);
      expect(reopened.equalizerPrefs.enabled, isTrue);
      expect(reopened.equalizerPrefs.customPresets.single.name, 'Вечер');
      await tester.runAsync(reopened.close);
    },
  );

  testWidgets('phone EQ renders 5 bands from settings and now playing', (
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

    final engine = _FakeEqAudioEngine();
    final playback = PlaybackController(engine);
    const captureKey = ValueKey('eq-phone-capture');
    await tester.pumpWidget(
      wrapSone(captureKey: captureKey, playback: playback, demo: true),
    );
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));

    // Open Now Playing on phone from MiniPlayer.
    await tester.tap(find.byType(MiniPlayer));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byKey(const ValueKey('phone-eq-button')), findsOneWidget);

    // Tap EQ card to open 5-band bottom sheet.
    await tester.ensureVisible(find.byKey(const ValueKey('phone-eq-button')));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(
      find.byKey(const ValueKey('phone-eq-button')),
      warnIfMissed: false,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    for (var i = 0; i < 5; i++) {
      expect(find.byKey(ValueKey('eq-band-col-5-$i')), findsOneWidget);
    }
    expect(find.byKey(const ValueKey('eq-band-col-10-0')), findsNothing);

    // Enable EQ and select Electronic preset.
    await tester.tap(find.byKey(const ValueKey('eq-enable-switch')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.tap(find.byKey(const ValueKey('eq-preset-electronic')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(playback.equalizer.enabled, isTrue);
    expect(playback.equalizer.presetId, 'electronic');

    // Drag first 5-band slider (60 Hz) up and verify paired bands (31 & 62) update.
    final sliderBox = tester.getRect(
      find.byKey(const ValueKey('eq-band-slider-0')),
    );
    await tester.tapAt(Offset(sliderBox.center.dx, sliderBox.top + 20));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(playback.equalizer.presetId, isNull);
    expect(playback.equalizer.bands[0], playback.equalizer.bands[1]);
    expect(playback.equalizer.bands[0], greaterThan(4.0));

    await saveCapture(tester, captureKey, 'equalizer-phone.png');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}

final class _FakeEqAudioEngine implements EqualizerAudioEngine {
  final _events = StreamController<AudioEvent>.broadcast(sync: true);
  EqualizerPrefs? lastPrefs;

  @override
  Stream<AudioEvent> get events => _events.stream;

  @override
  Future<void> setEqualizer(EqualizerPrefs prefs) async {
    lastPrefs = prefs;
  }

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
