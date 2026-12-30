import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart' show FontLoader;
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/playback.dart';
import 'package:sone/src/shell/demo_audio.dart';
import 'package:sone/src/shell/workspace.dart';
import 'package:sone/src/transfer/lan_sync_controller.dart';

Future<String?> _loadVisualFonts() async {
  const candidates = [
    ('/usr/share/fonts/noto/NotoSans-Regular.ttf', 'NotoSans'),
    ('/usr/share/fonts/noto/NotoSans-Bold.ttf', 'NotoSans'),
    ('/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf', 'NotoSans'),
    ('/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf', 'DejaVuSans'),
  ];
  String? family;
  final grouped = <String, List<File>>{};
  for (final (path, name) in candidates) {
    final file = File(path);
    if (file.existsSync()) {
      family ??= name;
      if (name == family) (grouped[name] ??= []).add(file);
    }
  }
  if (family != null) {
    for (final loadAs in {family, 'Roboto'}) {
      final loader = FontLoader(loadAs);
      for (final file in grouped[family]!) {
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

  Future<({PlaybackController playback, LanSyncController lanSync})>
  createHarness(WidgetTester tester) async {
    final dir = Directory.systemTemp.createTempSync('sone_sync_ui_');
    final folder = Directory('${dir.path}/Music')..createSync();
    final local = LocalLibraryController.openSync(
      databasePath: '${dir.path}/local.sqlite',
      defaultFolders: [
        LocalFolder(path: folder.path, label: 'Music', addedAtMs: 0),
      ],
    );
    final lanSync = LanSyncController(
      localLibrary: local,
      discoveryPort: 0,
      loopbackOnly: true,
    );
    final playback = PlaybackController(DemoAudioEngine(), advanceOnEnd: true);
    addTearDown(() async {
      lanSync.dispose();
      playback.dispose().ignore();
      await tester.runAsync(local.close);
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    return (playback: playback, lanSync: lanSync);
  }

  Widget wrapSone({
    required Key captureKey,
    required PlaybackController playback,
    required LanSyncController lanSync,
  }) => RepaintBoundary(
    key: captureKey,
    child: DefaultTextStyle.merge(
      style: fontFamily == null ? null : TextStyle(fontFamily: fontFamily),
      child: SoneApp(demo: true, playback: playback, lanSync: lanSync),
    ),
  );

  testWidgets('desktop main page shows sending and done sync status pills', (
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

    final harness = await createHarness(tester);
    harness.lanSync.debugSetBannerStatus(
      const LanSyncBannerStatus(
        kind: LanSyncActivityKind.sendingMedia,
        peerName: 'Pixel 8',
        completedItems: 14,
        totalItems: 48,
        transferredBytes: 42 * 1024 * 1024,
        totalBytes: 140 * 1024 * 1024,
      ),
    );

    const captureKey = ValueKey('sync-status-desktop-capture');
    await tester.pumpWidget(
      wrapSone(
        captureKey: captureKey,
        playback: harness.playback,
        lanSync: harness.lanSync,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    expect(find.byKey(const ValueKey('lan-sync-status-pill')), findsOneWidget);
    expect(find.text('Отправка · 14/48'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await saveCapture(tester, captureKey, 'sync-status-sending-desktop.png');

    harness.lanSync.debugSetBannerStatus(
      const LanSyncBannerStatus(
        kind: LanSyncActivityKind.completed,
        peerName: 'Pixel 8',
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('Готово · Pixel 8'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await saveCapture(tester, captureKey, 'sync-status-done-desktop.png');

    // Tapping completed pill dismisses it cleanly.
    await tester.tap(find.byKey(const ValueKey('lan-sync-status-pill')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.byKey(const ValueKey('lan-sync-status-pill')), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets(
    'phone main page shows receiving and error sync status pills without overflow',
    (tester) async {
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

      final harness = await createHarness(tester);
      harness.lanSync.debugSetBannerStatus(
        const LanSyncBannerStatus(
          kind: LanSyncActivityKind.receivingMedia,
          peerName: 'Windows PC',
          completedItems: 14,
          totalItems: 48,
          transferredBytes: 42 * 1024 * 1024,
          totalBytes: 140 * 1024 * 1024,
        ),
      );

      const captureKey = ValueKey('sync-status-phone-capture');
      await tester.pumpWidget(
        wrapSone(
          captureKey: captureKey,
          playback: harness.playback,
          lanSync: harness.lanSync,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(
        find.byKey(const ValueKey('lan-sync-status-pill')),
        findsOneWidget,
      );
      expect(find.text('Получение · 14/48'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await saveCapture(tester, captureKey, 'sync-status-receiving-phone.png');

      harness.lanSync.debugSetBannerStatus(
        const LanSyncBannerStatus(
          kind: LanSyncActivityKind.error,
          peerName: 'Windows PC',
          errorMessage: 'Sync failed with Windows PC.',
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('Ошибка синка'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await saveCapture(tester, captureKey, 'sync-status-error-phone.png');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );
}
