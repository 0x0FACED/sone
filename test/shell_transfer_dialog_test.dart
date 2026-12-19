import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart' show FontLoader, SystemChannels;
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:sone/l10n/generated/app_localizations.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/playback.dart';
import 'package:sone/src/shell/components.dart';
import 'package:sone/src/shell/design.dart';
import 'package:sone/src/shell/model.dart';
import 'package:sone/src/shell/settings_view.dart';
import 'package:sone/src/shell/transfer_dialog.dart';
import 'package:sone/src/transfer/lan_transfer.dart';
import 'package:sone/src/update/github_release.dart';
import 'package:sone/src/update/update_controller.dart';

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
    final loader = FontLoader(family);
    for (final file in grouped[family]!) {
      loader.addFont(
        Future.value(ByteData.sublistView(file.readAsBytesSync())),
      );
    }
    await loader.load();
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

  Widget wrapApp({required Key captureKey, required Widget child}) {
    final baseTheme = buildSoneTheme();
    final theme = fontFamily == null
        ? baseTheme
        : baseTheme.copyWith(
            textTheme: baseTheme.textTheme.apply(fontFamily: fontFamily),
          );
    return MaterialApp(
      locale: const Locale('ru'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: theme,
      home: RepaintBoundary(
        key: captureKey,
        child: DefaultTextStyle.merge(
          style: fontFamily == null ? null : TextStyle(fontFamily: fontFamily),
          child: Scaffold(
            backgroundColor: SonePalette.background,
            body: Center(child: child),
          ),
        ),
      ),
    );
  }

  testWidgets('branded QR dialog renders SoneMark and high error correction', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final done = Completer<void>();
    done.future.ignore();
    const captureKey = ValueKey('transfer-qr-capture');
    await tester.pumpWidget(
      wrapApp(
        captureKey: captureKey,
        child: LibraryTransferDialog(
          receive: true,
          openReceiver: ({required receive}) async => (
            code:
                'sone-transfer:2:42100:192.168.1.42:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
            done: done.future,
            close: () async {
              if (!done.isCompleted) done.complete();
            },
          ),
          exportLibrary: ({onProgress}) => (
            head: const Stream.empty(),
            tail: (_) => const Stream.empty(),
            summary: Future.value(_emptySummary(received: false)),
          ),
          importLibrary:
              (head, requestBlobs, isCancelled, {onProgress}) async =>
                  _emptySummary(received: true),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final qrFinder = find.byType(SoneTransferQrCode);
    expect(qrFinder, findsOneWidget);
    final qr = tester.widget<QrImageView>(find.byType(QrImageView));
    expect(qr.errorCorrectionLevel, QrErrorCorrectLevel.H);
    expect(find.byType(SoneMark), findsOneWidget);

    await saveCapture(tester, captureKey, 'transfer-qr-desktop.png');
  });

  testWidgets('phone scanner shows 1:1 square preview with accent reticle', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const captureKey = ValueKey('transfer-scanner-capture');
    await tester.pumpWidget(
      wrapApp(
        captureKey: captureKey,
        child: LibraryTransferDialog(
          receive: false,
          exportLibrary: ({onProgress}) => (
            head: const Stream.empty(),
            tail: (_) => const Stream.empty(),
            summary: Future.value(_emptySummary(received: false)),
          ),
          importLibrary:
              (head, requestBlobs, isCancelled, {onProgress}) async =>
                  _emptySummary(received: true),
          scannerPlaceholderBuilder: (_) => DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  const Color(0xFF20262B),
                  const Color(0xFF171C20),
                  SonePalette.onAccent.withValues(alpha: 0.7),
                ],
              ),
            ),
            child: const Center(
              child: Icon(
                Icons.qr_code_2_rounded,
                size: 72,
                color: Color(0x28F1F2F3),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final frame = find.byType(SoneTransferScannerFrame);
    expect(frame, findsOneWidget);
    final size = tester.getSize(frame);
    expect(size.width, closeTo(size.height, 0.5));
    expect(find.text('Помести QR-код внутрь рамки'), findsOneWidget);

    await saveCapture(tester, captureKey, 'transfer-scanner-phone.png');
  });

  testWidgets('dialog shows live transfer progress and scrollable change list', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const captureKey = ValueKey('transfer-live-capture');
    final finishGate = Completer<void>();
    final receiverDone = Completer<void>();
    receiverDone.future.ignore();
    late LanExchangeReceive capturedReceive;

    final changes = [
      const LibraryTransferChange(
        kind: LibraryTransferChangeKind.addedTrack,
        title: 'Midnight Echoes',
        detail: 'Lorn',
      ),
      const LibraryTransferChange(
        kind: LibraryTransferChangeKind.updatedTrack,
        title: 'Nightwalk (Remastered)',
        detail: 'Burial, Four Tet',
      ),
      const LibraryTransferChange(
        kind: LibraryTransferChangeKind.updatedPlaylist,
        title: 'Ночная дорога',
        detail: '18',
      ),
      for (var i = 1; i <= 18; i++)
        LibraryTransferChange(
          kind: i.isEven
              ? LibraryTransferChangeKind.updatedTrack
              : LibraryTransferChangeKind.addedTrack,
          title:
              'Трек коллекции №$i — очень длинное название для проверки переноса',
          detail: 'Исполнитель $i',
        ),
    ];

    final summary = LibraryTransferSummary(
      received: true,
      totalTracks: 148,
      transferredFiles: 12,
      skippedFiles: 138,
      transferredBytes: 84 * 1024 * 1024,
      addedTracks: 10,
      updatedTracks: 9,
      updatedPlaylists: 1,
      playlistsCount: 4,
      favoritesCount: 24,
      queueRestored: true,
      changes: changes,
    );

    await tester.pumpWidget(
      wrapApp(
        captureKey: captureKey,
        child: LibraryTransferDialog(
          receive: true,
          openReceiver: ({required receive}) async {
            capturedReceive = receive;
            return (
              code:
                  'sone-transfer:2:42100:192.168.1.42:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
              done: receiverDone.future,
              close: () async {
                if (!receiverDone.isCompleted) receiverDone.complete();
              },
            );
          },
          exportLibrary: ({onProgress}) => (
            head: const Stream.empty(),
            tail: (_) => const Stream.empty(),
            summary: Future.value(_emptySummary(received: false)),
          ),
          importLibrary: (head, requestBlobs, isCancelled, {onProgress}) async {
            await head.drain<void>();
            onProgress?.call(
              const LibraryTransferProgress(
                phase: LibraryTransferPhase.matching,
                completedItems: 84,
                totalItems: 140,
                currentItem: '03 - Signal.flac',
              ),
            );
            final blobs = await requestBlobs(() async => Uint8List(0));
            await blobs.drain<void>();
            onProgress?.call(
              const LibraryTransferProgress(
                phase: LibraryTransferPhase.transferring,
                completedItems: 7,
                totalItems: 12,
                transferredBytes: 54 * 1024 * 1024,
                totalBytes: 84 * 1024 * 1024,
                currentItem: 'Lorn — Midnight Echoes',
              ),
            );
            await finishGate.future;
            return summary;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    final transferFuture = capturedReceive(Stream.value([1, 2, 3]), (
      buildRequest,
    ) async {
      await buildRequest();
      return Stream.value([4, 5]);
    }, () => false);
    await tester.pump();
    await tester.pump();

    expect(find.text('64%'), findsOneWidget);
    expect(find.text('Lorn — Midnight Echoes'), findsOneWidget);
    expect(find.text('54.0 MB / 84.0 MB · 7/12'), findsOneWidget);
    await saveCapture(tester, captureKey, 'transfer-progress-desktop.png');

    finishGate.complete();
    await transferFuture;
    receiverDone.complete();
    await tester.pumpAndSettle();

    expect(find.text('Медиатека получена.'), findsOneWidget);
    expect(find.text('Midnight Echoes'), findsOneWidget);
    expect(find.text('Ночная дорога'), findsOneWidget);
    expect(find.text('Закрыть'), findsOneWidget);

    await saveCapture(tester, captureKey, 'transfer-summary-desktop.png');

    // Verify scrolling inside the dialog body keeps header & footer visible
    // and reveals items further down on a narrow phone viewport too.
    tester.view.physicalSize = const Size(390, 844);
    await tester.pumpAndSettle();
    await saveCapture(tester, captureKey, 'transfer-summary-phone.png');

    final scrollView = find.byType(SingleChildScrollView);
    expect(scrollView, findsOneWidget);
    await tester.drag(scrollView, const Offset(0, -400));
    await tester.pumpAndSettle();
    expect(find.text('Закрыть'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('receive dialog exposes copyable pairing code', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    String? clipboardText;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboardText = (call.arguments as Map)['text'] as String?;
        } else if (call.method == 'Clipboard.getData') {
          return <String, dynamic>{'text': clipboardText};
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    const code =
        'sone-transfer:2:42100:192.168.1.42:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
    final done = Completer<void>();
    done.future.ignore();
    await tester.pumpWidget(
      wrapApp(
        captureKey: const ValueKey('transfer-copy-capture'),
        child: LibraryTransferDialog(
          receive: true,
          openReceiver: ({required receive}) async => (
            code: code,
            done: done.future,
            close: () async {
              if (!done.isCompleted) done.complete();
            },
          ),
          exportLibrary: ({onProgress}) => (
            head: const Stream.empty(),
            tail: (_) => const Stream.empty(),
            summary: Future.value(_emptySummary(received: false)),
          ),
          importLibrary:
              (head, requestBlobs, isCancelled, {onProgress}) async =>
                  _emptySummary(received: true),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final codeWidget = tester.widget<SelectableText>(
      find.byKey(const ValueKey('transfer-pairing-code')),
    );
    expect(codeWidget.data, code);

    await tester.tap(find.byKey(const ValueKey('transfer-copy-code')));
    await tester.pump();
    expect(clipboardText, code);
    expect(find.text('Скопировано'), findsOneWidget);

    // Dismissing cancels the copied feedback timer cleanly with no leaks.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets(
    'desktop send validates, pastes and transfers over loopback pairing code',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late final LanReceiver receiver;
      var importedBytes = 0;
      await tester.runAsync(() async {
        receiver = await LanReceiver.openExchange(
          loopbackOnly: true,
          receive: (head, requestBlobs, isCancelled) async {
            final headBytes = await head.fold<int>(0, (n, c) => n + c.length);
            final blobs = await requestBlobs(
              () async => Uint8List.fromList([7, 8]),
            );
            final tailBytes = await blobs.fold<int>(0, (n, c) => n + c.length);
            importedBytes = headBytes + tailBytes;
          },
        );
      });
      addTearDown(() => tester.runAsync(receiver.close));

      // Wrap whitespace around the code to verify input normalization.
      final wrappedCode =
          '  ${receiver.code.substring(0, 20)}\n${receiver.code.substring(20)}  ';

      const captureKey = ValueKey('transfer-send-code-desktop-capture');
      await tester.pumpWidget(
        wrapApp(
          captureKey: captureKey,
          child: LibraryTransferDialog(
            receive: false,
            allowCamera: false,
            allowLoopback: true,
            exportLibrary: ({onProgress}) => (
              head: Stream.value([1, 2, 3]),
              tail: (_) => Stream.value([4, 5, 6, 7]),
              summary: Future.value(
                LibraryTransferSummary(
                  received: false,
                  totalTracks: 1,
                  transferredFiles: 1,
                  skippedFiles: 0,
                  transferredBytes: 7,
                  addedTracks: 0,
                  updatedTracks: 0,
                  updatedPlaylists: 0,
                  playlistsCount: 0,
                  favoritesCount: 0,
                  queueRestored: false,
                  changes: const [],
                ),
              ),
            ),
            importLibrary:
                (head, requestBlobs, isCancelled, {onProgress}) async =>
                    _emptySummary(received: true),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Opens directly in manual code-entry mode on desktop without a scanner.
      expect(find.byType(SoneTransferScannerFrame), findsNothing);
      expect(find.byKey(const ValueKey('transfer-code-input')), findsOneWidget);
      await saveCapture(tester, captureKey, 'transfer-send-code-desktop.png');

      // Invalid pairing code stays in entry mode and displays error message.
      await tester.enterText(
        find.byKey(const ValueKey('transfer-code-input')),
        'not-a-sone-code',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('transfer-continue')));
      await tester.pumpAndSettle();
      expect(find.text('Это не код переноса медиатеки Sone.'), findsOneWidget);

      // Entering the valid wrapped code clears the error and advances to confirmation.
      await tester.enterText(
        find.byKey(const ValueKey('transfer-code-input')),
        wrappedCode,
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('transfer-continue')));
      await tester.pumpAndSettle();
      expect(find.text('Отправить с заменой'), findsOneWidget);

      // Confirm and run full encrypted loopback exchange in the real async zone.
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const ValueKey('transfer-confirm-send')));
        await receiver.done;
        // Allow _send() to receive the final ack frame and finish cleanup.
        await Future<void>.delayed(const Duration(milliseconds: 80));
      });
      await tester.pump();
      await tester.pumpAndSettle();

      expect(importedBytes, 7);
      expect(find.text('Медиатека отправлена.'), findsOneWidget);
    },
  );

  testWidgets('phone send toggles cleanly between QR scanner and code entry', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const captureKey = ValueKey('transfer-send-mode-phone-capture');
    await tester.pumpWidget(
      wrapApp(
        captureKey: captureKey,
        child: LibraryTransferDialog(
          receive: false,
          allowCamera: true,
          scannerPlaceholderBuilder: (_) => const SizedBox.expand(),
          exportLibrary: ({onProgress}) => (
            head: const Stream.empty(),
            tail: (_) => const Stream.empty(),
            summary: Future.value(_emptySummary(received: false)),
          ),
          importLibrary:
              (head, requestBlobs, isCancelled, {onProgress}) async =>
                  _emptySummary(received: true),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(SoneTransferScannerFrame), findsOneWidget);
    expect(find.byKey(const ValueKey('transfer-code-input')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('transfer-mode-code')));
    await tester.pumpAndSettle();
    expect(find.byType(SoneTransferScannerFrame), findsNothing);
    expect(find.byKey(const ValueKey('transfer-code-input')), findsOneWidget);
    await saveCapture(tester, captureKey, 'transfer-send-code-phone.png');

    await tester.tap(find.byKey(const ValueKey('transfer-mode-camera')));
    await tester.pumpAndSettle();
    expect(find.byType(SoneTransferScannerFrame), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'SettingsView shows both send and receive transfer rows on desktop and Android',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync(
        'sone_settings_transfer_',
      );
      addTearDown(() => dir.deleteSync(recursive: true));
      final local = LocalLibraryController.openSync(
        databasePath: '${dir.path}/local.sqlite',
      );
      addTearDown(() => tester.runAsync(local.close));
      final playback = PlaybackController(_FakeAudioEngine());
      final model = ShellController(playback: playback, localLibrary: local);
      addTearDown(() {
        model.dispose();
        playback.dispose();
      });

      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.view.devicePixelRatio = 1;

      for (final platform in [TargetPlatform.linux, TargetPlatform.android]) {
        final phone = platform == TargetPlatform.android;
        tester.view.physicalSize = phone
            ? const Size(390, 844)
            : const Size(1280, 720);
        debugDefaultTargetPlatformOverride = platform;
        try {
          final captureKey = ValueKey('settings-transfer-$platform');
          await tester.pumpWidget(
            wrapApp(
              captureKey: captureKey,
              child: SettingsView(
                model: model,
                compact: phone,
                localLibrary: local,
              ),
            ),
          );
          await tester.pumpAndSettle();
          final syncRow = find.byKey(
            const ValueKey('settings-sync-and-transfer'),
          );
          expect(syncRow, findsOneWidget);
          await tester.tap(syncRow);
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('settings-transfer-receive')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('settings-transfer-send')),
            findsOneWidget,
          );
          await saveCapture(
            tester,
            captureKey,
            phone
                ? 'settings-transfer-phone.png'
                : 'settings-transfer-desktop.png',
          );
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      }
    },
  );

  testWidgets(
    'About section lays out primary and secondary actions cleanly on phone and desktop',
    (tester) async {
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.view.devicePixelRatio = 1;

      final release = parseGitHubRelease({
        'tag_name': 'v1.4.0',
        'draft': false,
        'prerelease': false,
        'published_at': '2026-12-13T20:00:00Z',
        'html_url': 'https://github.com/0x0FACED/sone/releases/tag/v1.4.0',
        'assets': [
          {
            'name': 'sone-v1.4.0-android.apk',
            'state': 'uploaded',
            'size': 28 * 1024 * 1024,
            'digest':
                'sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
            'browser_download_url':
                'https://github.com/0x0FACED/sone/releases/download/v1.4.0/sone-v1.4.0-android.apk',
          },
        ],
      });

      final downloadGate = Completer<String>();
      final updates = UpdateController(
        installedVersion: () async => '1.3.0',
        latestRelease: () async => release,
        openReleasePage: (_) async => true,
        android: (
          download: (asset, onProgress) => downloadGate.future,
          install: (_, _) async => AndroidInstallResult.opened,
        ),
      );
      final playback = PlaybackController(_FakeAudioEngine());
      final model = ShellController(playback: playback);
      addTearDown(() {
        model.dispose();
        playback.dispose();
        updates.dispose();
      });

      // Phone available state: wide primary button + single horizontal secondary row.
      tester.view.physicalSize = const Size(390, 844);
      const phoneKey = ValueKey('about-phone-capture');
      await tester.pumpWidget(
        wrapApp(
          captureKey: phoneKey,
          child: SettingsView(model: model, compact: true, updates: updates),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Скачать APK'));
      await tester.pumpAndSettle();

      final ghRect = tester.getRect(find.text('Релиз GitHub'));
      final checkRect = tester.getRect(find.text('Проверить'));
      expect((ghRect.center.dy - checkRect.center.dy).abs(), lessThan(2.0));
      await saveCapture(tester, phoneKey, 'about-available-phone.png');

      // Phone ready state: primary install button + single secondary release button.
      await tester.tap(find.text('Скачать APK'));
      await tester.pump();
      downloadGate.complete('/tmp/sone-v1.4.0.apk');
      await tester.pumpAndSettle();
      expect(find.text('Установить обновление'), findsOneWidget);
      expect(find.text('Релиз GitHub'), findsOneWidget);
      expect(find.text('Проверить'), findsNothing);
      await saveCapture(tester, phoneKey, 'about-ready-phone.png');

      // Desktop available state: single horizontal strip.
      tester.view.physicalSize = const Size(1280, 720);
      const desktopKey = ValueKey('about-desktop-capture');
      await tester.pumpWidget(
        wrapApp(
          captureKey: desktopKey,
          child: SettingsView(model: model, compact: false, updates: updates),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('О приложении'));
      await tester.pumpAndSettle();
      await saveCapture(tester, desktopKey, 'about-ready-desktop.png');
    },
  );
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

LibraryTransferSummary _emptySummary({required bool received}) =>
    LibraryTransferSummary(
      received: received,
      totalTracks: 0,
      transferredFiles: 0,
      skippedFiles: 0,
      transferredBytes: 0,
      addedTracks: 0,
      updatedTracks: 0,
      updatedPlaylists: 0,
      playlistsCount: 0,
      favoritesCount: 0,
      queueRestored: false,
      changes: const [],
    );
