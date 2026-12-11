import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/local/audio_metadata.dart';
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

  Future<LocalLibraryController> openLibrary(
    Directory dir,
    List<(String file, String title, String artist)> specs,
  ) async {
    final music = Directory('${dir.path}/Music')..createSync();
    for (final (file, _, _) in specs) {
      File('${music.path}/$file').writeAsStringSync('audio-$file');
    }
    final local = LocalLibraryController.openSync(
      databasePath: '${dir.path}/local.sqlite',
      defaultFolders: [
        LocalFolder(path: music.path, label: 'Music', addedAtMs: 0),
      ],
      readMetadata: (path) async {
        for (final (file, title, artist) in specs) {
          if (path.endsWith(file)) {
            return AudioMetadata(
              title: title,
              artist: artist,
              album: 'Night Tapes',
              duration: const Duration(minutes: 3, seconds: 15),
            );
          }
        }
        return const AudioMetadata(
          title: '',
          artist: '',
          album: '',
          duration: Duration.zero,
        );
      },
    );
    await local.setRemoteArtworkEnabled(false);
    await local.rescan();
    return local;
  }

  Widget wrapSone({
    required Key captureKey,
    required PlaybackController playback,
    required LocalLibraryController local,
  }) => RepaintBoundary(
    key: captureKey,
    child: DefaultTextStyle.merge(
      style: fontFamily == null ? null : TextStyle(fontFamily: fontFamily),
      child: SoneApp(playback: playback, localLibrary: local),
    ),
  );

  testWidgets(
    'floating selection bar keeps list stationary and edits in batch',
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

      final dir = Directory.systemTemp.createTempSync('sone_selection_bar_');
      addTearDown(() => dir.deleteSync(recursive: true));

      final local = (await tester.runAsync(
        () => openLibrary(dir, const [
          ('01.mp3', 'Midnight Echoes', ''),
          ('02.mp3', 'Low Tide', ''),
          ('03.mp3', 'Signal Drift', 'Harbor Lines'),
          ('04.mp3', 'Harbor Mist', 'Lorn'),
        ]),
      ))!;
      final playback = PlaybackController(_FakeAudioEngine());
      const captureKey = ValueKey('selection-bar-desktop-capture');

      await tester.pumpWidget(
        wrapSone(captureKey: captureKey, playback: playback, local: local),
      );
      await tester.pumpAndSettle();

      // First verify the streamlined single-track menu.
      final menuButtons = find.byTooltip('Действия с треком');
      await tester.tap(menuButtons.first);
      await tester.pumpAndSettle();
      expect(find.text('Воспроизвести следующим'), findsOneWidget);
      expect(find.text('Добавить в очередь'), findsOneWidget);
      expect(find.text('Редактировать'), findsOneWidget);
      expect(find.text('Воспроизвести'), findsNothing);
      expect(find.text('Выбрать треки'), findsNothing);
      await saveCapture(tester, captureKey, 'track-menu-desktop.png');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      // Long-press on desktop enters selection mode without shifting rows.
      final first = find.text('Midnight Echoes');
      final second = find.text('Low Tide');
      final firstTopBefore = tester.getTopLeft(first).dy;

      await tester.longPress(first, kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(first).dy, firstTopBefore);
      expect(
        find.byKey(const ValueKey('local-library-selection')),
        findsOneWidget,
      );

      await tester.tap(second);
      await tester.pumpAndSettle();
      expect(find.text('Выбрано 2 трека'), findsOneWidget);
      await saveCapture(tester, captureKey, 'selection-bar-desktop.png');

      // Batch-edit the artist of both selected tracks at once.
      await tester.tap(find.byKey(const ValueKey('selection-edit')));
      await tester.pumpAndSettle();
      expect(find.text('Редактировать треки (2)'), findsOneWidget);
      await saveCapture(tester, captureKey, 'selection-batch-edit-desktop.png');

      await tester.enterText(find.byType(TextField).last, 'Burial');
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('Сохранить'));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('local-library-selection')),
        findsNothing,
      );
      expect(
        local.tracks.where((t) => t.artist == 'Burial').map((t) => t.title),
        unorderedEquals(['Midnight Echoes', 'Low Tide']),
      );

      // Batch add to queue & batch favorite.
      await tester.longPress(first, kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      await tester.tap(second);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('selection-favorite')));
      await tester.pumpAndSettle();
      expect(local.favoritePaths.length, 2);

      await tester.longPress(first, kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      await tester.tap(second);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('selection-queue-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Добавить в очередь'));
      await tester.pumpAndSettle();
      expect(playback.state.track?.title, 'Low Tide');
      expect(playback.state.upcoming.map((t) => t.title), ['Midnight Echoes']);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(local.close);
    },
  );

  testWidgets('phone floating selection bar floats cleanly above mini player', (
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

    final dir = Directory.systemTemp.createTempSync('sone_selection_phone_');
    addTearDown(() => dir.deleteSync(recursive: true));

    final local = (await tester.runAsync(
      () => openLibrary(dir, const [
        ('01.mp3', 'Midnight Echoes', 'Lorn'),
        ('02.mp3', 'Low Tide', 'Harbor Lines'),
        ('03.mp3', 'Signal Drift', 'Harbor Lines'),
        ('04.mp3', 'Harbor Mist', 'Lorn'),
      ]),
    ))!;
    final playback = PlaybackController(_FakeAudioEngine());
    const captureKey = ValueKey('selection-bar-phone-capture');

    await tester.pumpWidget(
      wrapSone(captureKey: captureKey, playback: playback, local: local),
    );
    await tester.pumpAndSettle();

    // Start playback so MiniPlayer is visible at the bottom.
    await tester.tap(find.text('Signal Drift'));
    await tester.pumpAndSettle();
    expect(find.byType(MiniPlayer), findsOneWidget);

    final first = find.text('Midnight Echoes');
    final second = find.text('Low Tide');
    final firstTopBefore = tester.getTopLeft(first).dy;

    await tester.longPress(first, kind: PointerDeviceKind.touch);
    await tester.pumpAndSettle();
    await tester.tap(second);
    await tester.pumpAndSettle();

    expect(tester.getTopLeft(first).dy, firstTopBefore);
    final bar = find.byKey(const ValueKey('local-library-selection'));
    final miniPlayer = find.byType(MiniPlayer);
    expect(bar, findsOneWidget);
    // Selection bar must sit completely above MiniPlayer with no overlap.
    expect(
      tester.getBottomLeft(bar).dy,
      lessThanOrEqualTo(tester.getTopLeft(miniPlayer).dy),
    );

    await saveCapture(tester, captureKey, 'selection-bar-phone.png');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(local.close);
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
        Duration.zero,
        const Duration(minutes: 3, seconds: 15),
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
