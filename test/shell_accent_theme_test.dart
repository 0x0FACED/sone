import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/local/audio_metadata.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/playback.dart';
import 'package:sone/src/shell/artwork.dart';
import 'package:sone/src/shell/components.dart';
import 'package:sone/src/shell/design.dart';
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

Future<Uint8List> _solidPng(Color color) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder, const Rect.fromLTWH(0, 0, 128, 128));
  canvas.drawRect(const Rect.fromLTWH(0, 0, 128, 128), Paint()..color = color);
  for (var i = 0; i < 128; i += 4) {
    canvas.drawLine(
      Offset(i.toDouble(), 0),
      Offset(0, i.toDouble()),
      Paint()
        ..color = color.withValues(alpha: 0.85)
        ..strokeWidth = 2,
    );
  }
  final picture = recorder.endRecording();
  final image = await picture.toImage(128, 128);
  try {
    final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    return data.buffer.asUint8List();
  } finally {
    image.dispose();
    picture.dispose();
  }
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

  Color readSoneMarkColor(WidgetTester tester) {
    final box = tester.widget<DecoratedBox>(
      find
          .descendant(
            of: find.byType(SoneMark).first,
            matching: find.byType(DecoratedBox),
          )
          .first,
    );
    return (box.decoration as BoxDecoration).color!;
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
    'persists accent preferences and extracts real PNG cover colors',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('sone_accent_persist_');
      addTearDown(() => dir.deleteSync(recursive: true));

      final music = Directory('${dir.path}/Music')..createSync();
      File('${music.path}/blue.mp3').writeAsStringSync('audio-blue');
      File('${music.path}/plain.mp3').writeAsStringSync('audio-plain');

      final bluePng = (await tester.runAsync(
        () => _solidPng(const Color(0xFF1E66E6)),
      ))!;
      final extracted = (await tester.runAsync(
        () => extractArtworkAccent(bluePng),
      ))!;
      expect(extracted.b, greaterThan(extracted.r));

      final monoPng = (await tester.runAsync(
        () => _solidPng(const Color(0xFF404040)),
      ))!;
      final extractedMono = (await tester.runAsync(
        () => extractArtworkAccent(monoPng),
      ))!;
      expect(HSLColor.fromColor(extractedMono).saturation, lessThan(0.15));

      final dbPath = '${dir.path}/local.sqlite';
      final local = LocalLibraryController.openSync(
        databasePath: dbPath,
        defaultFolders: [
          LocalFolder(path: music.path, label: 'Music', addedAtMs: 0),
        ],
        readMetadata: (path) async => AudioMetadata(
          title: path.endsWith('blue.mp3') ? 'Blue Horizon' : 'Plain Song',
          artist: 'Artist',
          album: 'Album',
          duration: const Duration(minutes: 3),
        ),
      );
      await tester.runAsync(() async {
        await local.setRemoteArtworkEnabled(false);
        await local.rescan();
        await local.updateTrackMetadata(
          path: '${music.path}/blue.mp3',
          title: 'Blue Horizon',
          artist: 'Artist',
          artworkBytes: bluePng,
        );
        await local.setAccentPrefs(
          const AccentPrefs(
            preset: AccentColorPreset.amber,
            followArtwork: true,
          ),
        );
        await local.close();
      });

      final reopened = LocalLibraryController.openSync(databasePath: dbPath);
      expect(
        reopened.accentPrefs,
        const AccentPrefs(preset: AccentColorPreset.amber, followArtwork: true),
      );

      const captureKey = ValueKey('accent-real-capture');
      final playback = PlaybackController(_FakeAudioEngine());
      await tester.pumpWidget(
        wrapSone(
          captureKey: captureKey,
          playback: playback,
          localLibrary: reopened,
        ),
      );
      await tester.pumpAndSettle();

      // Before playing any track, accent falls back to the saved amber preset.
      expect(readSoneMarkColor(tester), Color(AccentColorPreset.amber.argb));
      expect(reopened.hasCustomArtwork('${music.path}/blue.mp3'), isTrue);

      Future<void> playTrack(String title) async {
        final target = find.text(title).first;
        await tester.tap(target);
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(target);
        await tester.pump();
      }

      // Playing track with a cobalt-blue cover shifts SoneMark to blue.
      await playTrack('Blue Horizon');
      expect(playback.state.track?.title, 'Blue Horizon');
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pumpAndSettle();
        if (readSoneMarkColor(tester) != Color(AccentColorPreset.amber.argb)) {
          break;
        }
      }
      final blueMark = readSoneMarkColor(tester);
      expect(blueMark.b, greaterThan(blueMark.r));
      expect(blueMark, isNot(Color(AccentColorPreset.amber.argb)));

      // Playing track without artwork gracefully falls back to preset amber.
      await playTrack('Plain Song');
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pumpAndSettle();
        if (readSoneMarkColor(tester) == Color(AccentColorPreset.amber.argb)) {
          break;
        }
      }
      expect(readSoneMarkColor(tester), Color(AccentColorPreset.amber.argb));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(reopened.close);
    },
  );

  testWidgets('desktop preset selection recolors logo and library screens', (
    tester,
  ) async {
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

    const captureKey = ValueKey('accent-desktop-capture');
    await tester.pumpWidget(
      wrapSone(
        captureKey: captureKey,
        playback: PlaybackController(_FakeAudioEngine()),
        demo: true,
      ),
    );
    await tester.pumpAndSettle();

    // Default signature mint logo.
    expect(readSoneMarkColor(tester), SonePalette.accent);

    // Navigate to Settings and switch accent to Amber.
    await tester.tap(find.text('Настройки'));
    await tester.pumpAndSettle();
    expect(find.text('Оформление'), findsOneWidget);
    expect(find.text('Цвет акцента'), findsOneWidget);
    expect(find.text('Акцент из обложки трека'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('accent-preset-amber')));
    await tester.pumpAndSettle();
    expect(readSoneMarkColor(tester), Color(AccentColorPreset.amber.argb));
    await saveCapture(tester, captureKey, 'accent-settings-desktop.png');

    // Return to main library and start a track so active row, sidebar & player bar show Amber.
    await tester.tap(find.text('Моя музыка').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Low Tide').first);
    await tester.pumpAndSettle();
    expect(readSoneMarkColor(tester), Color(AccentColorPreset.amber.argb));
    await saveCapture(tester, captureKey, 'accent-library-amber-desktop.png');

    // Switch to Lavender and view the Playlists screen + recolored logo.
    await tester.tap(find.text('Настройки'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('accent-preset-lavender')));
    await tester.pumpAndSettle();
    expect(readSoneMarkColor(tester), Color(AccentColorPreset.lavender.argb));
    await tester.tap(find.text('Моя музыка').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Плейлисты').first);
    await tester.pumpAndSettle();
    await saveCapture(
      tester,
      captureKey,
      'accent-playlists-lavender-desktop.png',
    );

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('phone follow-artwork adapts logo, main library, and now playing', (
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

    const captureKey = ValueKey('accent-phone-capture');
    await tester.pumpWidget(
      wrapSone(
        captureKey: captureKey,
        playback: PlaybackController(_FakeAudioEngine()),
        demo: true,
      ),
    );
    await tester.pumpAndSettle();

    // Open Settings on phone, enable cover-derived accent and pick Coral fallback.
    await tester.tap(find.text('Настройки'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('accent-preset-coral')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('accent-from-artwork-switch')));
    await tester.pumpAndSettle();
    await saveCapture(tester, captureKey, 'accent-settings-phone.png');

    // Play a track with warm rose/berry artwork (artwork 0) and inspect phone library + MiniPlayer.
    await tester.tap(find.text('Медиатека'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Midnight Signals').first);
    await tester.pumpAndSettle();
    final roseMark = readSoneMarkColor(tester);
    expect(roseMark, isNot(Color(AccentColorPreset.coral.argb)));
    expect(roseMark.r, greaterThan(roseMark.g));
    await saveCapture(tester, captureKey, 'accent-artwork-phone.png');

    // Play a track with cool blue artwork (artwork 1) and open Now Playing sheet.
    await tester.tap(find.text('Blue Hours').first);
    await tester.pumpAndSettle();
    final blueMark = readSoneMarkColor(tester);
    expect(blueMark, isNot(roseMark));
    expect(blueMark.b, greaterThan(blueMark.r));

    await tester.tap(find.byType(MiniPlayer));
    await tester.pumpAndSettle();
    expect(find.byType(NowPlayingPage), findsOneWidget);
    await saveCapture(tester, captureKey, 'accent-now-playing-phone.png');

    await tester.pumpWidget(const SizedBox.shrink());
  });
}

final class _FakeAudioEngine implements AudioEngine {
  final _events = StreamController<AudioEvent>.broadcast();

  @override
  Stream<AudioEvent> get events => _events.stream;

  @override
  Future<AudioProgress?> open(String localPath, int session) async =>
      AudioProgress(
        session,
        const Duration(minutes: 1, seconds: 12),
        const Duration(minutes: 4, seconds: 3),
        true,
      );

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
