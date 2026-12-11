import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart' show FontLoader;
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:sone/l10n/generated/app_localizations.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/shell/components.dart';
import 'package:sone/src/shell/design.dart';
import 'package:sone/src/shell/transfer_dialog.dart';
import 'package:sone/src/transfer/lan_transfer.dart';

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

  final dartBin = File(Platform.resolvedExecutable);
  final cacheDir = dartBin.parent.parent.parent;
  final iconFont = File(
    '${cacheDir.path}/artifacts/material_fonts/MaterialIcons-Regular.otf',
  );
  if (iconFont.existsSync()) {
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
