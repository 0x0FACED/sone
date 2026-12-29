import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/l10n/generated/app_localizations.dart';
import 'package:sone/src/library.dart';
import 'package:sone/src/local/audio_metadata.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/platform/android_audio_focus.dart';
import 'package:sone/src/platform/desktop_audio_focus.dart';
import 'package:sone/src/playback.dart';
import 'package:sone/src/session/session.dart';
import 'package:sone/src/shell/components.dart';
import 'package:sone/src/shell/design.dart';
import 'package:sone/src/shell/duplicates_sheet.dart';
import 'package:sone/src/shell/library_view.dart';
import 'package:sone/src/shell/model.dart';
import 'package:sone/src/shell/player_view.dart';
import 'package:sone/src/shell/playlist_view.dart';
import 'package:sone/src/shell/search_view.dart';
import 'package:sone/src/shell/settings_view.dart';
import 'package:sone/src/shell/workspace.dart';
import 'package:sone/src/update/github_release.dart';
import 'package:sone/src/update/update_controller.dart';

void main() {
  test(
    'restores playback modes changed from the shell and media controls',
    () async {
      final dir = Directory.systemTemp.createTempSync('sone_modes_');
      addTearDown(() => dir.deleteSync(recursive: true));

      Future<void> session(
        bool shuffle,
        RepeatMode repeat, {
        void Function(ShellController, PlaybackController)? change,
        bool immediateExit = false,
      }) async {
        final local = LocalLibraryController.openSync(
          databasePath: '${dir.path}/local.sqlite',
        );
        final playback = PlaybackController(_FakeAudioEngine());
        final model = ShellController(playback: playback, localLibrary: local);
        try {
          expect(model.shuffle, shuffle);
          expect(model.repeat, repeat);
          expect(playback.state.shuffle, shuffle);
          expect(playback.state.repeat, repeat);
          change?.call(model, playback);
          if (!immediateExit) {
            await Future<void>.delayed(Duration.zero);
            expect(local.shuffle, playback.state.shuffle);
            expect(local.repeat, playback.state.repeat);
          }
        } finally {
          model.dispose();
          await playback.dispose();
          await local.close();
        }
      }

      await session(
        false,
        RepeatMode.off,
        change: (model, _) {
          model.setShuffle(true);
          model.setRepeat(RepeatMode.one);
        },
      );
      await session(
        true,
        RepeatMode.one,
        change: (_, playback) {
          playback.setRepeat(RepeatMode.all);
        },
      );
      await session(
        true,
        RepeatMode.all,
        immediateExit: true,
        change: (_, playback) {
          playback.setShuffle(false);
          playback.setRepeat(RepeatMode.one);
          playback.setRepeat(RepeatMode.off);
        },
      );
      await session(false, RepeatMode.off);
    },
  );

  testWidgets(
    'folder rescan stays in navigation and clear of search at desktop widths',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final dir = Directory.systemTemp.createTempSync('sone_wide_rescan_');
      final music = Directory('${dir.path}/Music')..createSync();
      final local = LocalLibraryController.openSync(
        databasePath: '${dir.path}/local.sqlite',
        defaultFolders: [
          LocalFolder(path: music.path, label: 'Music', addedAtMs: 0),
        ],
        remoteArtworkNetwork: false,
      );
      addTearDown(() async {
        await local.close();
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final playback = PlaybackController(_FakeAudioEngine());

      await tester.pumpWidget(SoneApp(playback: playback, localLibrary: local));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Search'));
      await tester.pumpAndSettle();
      for (final width in [1280.0, 1024.0, 800.0]) {
        tester.view.physicalSize = Size(width, 800);
        await tester.pumpAndSettle();
        final button = tester.getRect(find.byIcon(Icons.refresh_rounded));
        final search = tester.getRect(find.byType(SearchView));
        final mark = tester.getRect(find.byType(SoneMark));
        expect(button.right, lessThanOrEqualTo(search.left));
        if (width >= 960) {
          expect(
            button.left,
            greaterThan(tester.getRect(find.text('Sone')).right),
          );
          expect(button.center.dy, closeTo(mark.center.dy, 1));
        } else {
          expect(button.top, greaterThanOrEqualTo(mark.bottom));
          expect(button.center.dx, closeTo(mark.center.dx, 1));
        }
      }
    },
  );

  testWidgets('Scanning leaves the library header and search in place', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final dir = Directory.systemTemp.createTempSync('sone_scan_status_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final music = Directory('${dir.path}/Music')..createSync();
    File('${music.path}/signal.mp3').writeAsStringSync('audio');
    late Completer<AudioMetadata> gate;
    final local = LocalLibraryController.openSync(
      databasePath: '${dir.path}/local.sqlite',
      defaultFolders: [
        LocalFolder(path: music.path, label: 'Music', addedAtMs: 0),
      ],
      readMetadata: (_) => gate.future,
    );
    final playback = PlaybackController(_FakeAudioEngine());
    await tester.pumpWidget(SoneApp(playback: playback, localLibrary: local));
    await tester.pumpAndSettle();
    final search = find.byType(SoneSearchField);
    final title = find.text('My Music');
    final searchBefore = tester.getRect(search);
    final titleBefore = tester.getRect(title);

    await tester.runAsync(() async {
      gate = Completer<AudioMetadata>();
      final scan = local.rescan();
      try {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(tester.getRect(search), searchBefore);
        expect(tester.getRect(title), titleBefore);
        expect(find.text('Scanning…'), findsNothing);
      } finally {
        gate.complete(
          const AudioMetadata(
            title: 'Signal',
            artist: '',
            album: '',
            duration: Duration(seconds: 10),
          ),
        );
        await scan.timeout(const Duration(seconds: 5));
      }
    });
    await tester.pumpAndSettle();
    expect(tester.getRect(search), searchBefore);
    expect(find.text('Signal'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(local.close);
  });

  testWidgets(
    'opens local library without Telegram blocking and plays local tracks',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final dir = Directory.systemTemp.createTempSync('sone_shell_local_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final downloads = Directory('${dir.path}/Downloads')..createSync();
      final audioFile = File('${downloads.path}/song.mp3')
        ..writeAsStringSync('audio');

      final localLibrary = await tester.runAsync(() async {
        final lib = LocalLibraryController.openSync(
          databasePath: '${dir.path}/local.sqlite',
          defaultFolders: [
            LocalFolder(path: downloads.path, label: 'Downloads', addedAtMs: 0),
          ],
          readMetadata: (_) async => const AudioMetadata(
            title: 'Local Breeze',
            artist: 'Sone Artist',
            album: 'Test Album',
            duration: Duration(seconds: 120),
          ),
        );
        await lib.rescan();
        return lib;
      });

      final engine = _FakeAudioEngine();
      final playback = PlaybackController(engine, advanceOnEnd: true);
      final session = _StubSession();

      await tester.pumpWidget(
        SoneApp(
          playback: playback,
          localLibrary: localLibrary,
          session: session,
        ),
      );
      await tester.pumpAndSettle();

      // App opens straight to the library without forcing Telegram auth.
      expect(session.startCalls, 0);
      expect(find.text('Local Breeze'), findsOneWidget);
      expect(find.text('Downloads'), findsOneWidget);
      expect(find.text('Connect Telegram'), findsNothing);
      expect(find.text('Add folder'), findsNothing);
      expect(find.byTooltip('Rescan local folders'), findsOneWidget);

      await tester.tap(find.text('Favorites'));
      await tester.pumpAndSettle();
      expect(find.text('Connect Telegram'), findsNothing);
      expect(find.text('Add folder'), findsNothing);
      expect(find.byTooltip('Rescan local folders'), findsOneWidget);

      // Selecting the local folder source scopes tracks to it.
      await tester.tap(find.text('Downloads'));
      await tester.pumpAndSettle();
      expect(find.text('Local Breeze'), findsOneWidget);
      expect(find.text('Remove folder'), findsOneWidget);

      // Single click selects immediately without waiting for double-tap timeout,
      // and a quick second click starts playback on the local path.
      await tester.tap(find.text('Local Breeze'));
      await tester.pump();
      expect(engine.openedPaths, isEmpty);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('Local Breeze'));
      await tester.pumpAndSettle();
      expect(engine.openedPaths, [audioFile.path]);
      expect(playback.state.status, PlaybackStatus.playing);

      // Hovering the playing track row shows Pause and toggles pause/resume.
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: Offset.zero);
      addTearDown(gesture.removePointer);
      await gesture.moveTo(tester.getCenter(find.text('Local Breeze').first));
      await tester.pumpAndSettle();

      final rowPause = find.descendant(
        of: find.byType(CustomScrollView).first,
        matching: find.byTooltip('Pause'),
      );
      expect(rowPause, findsOneWidget);
      await tester.tap(rowPause);
      await tester.pumpAndSettle();
      expect(playback.state.status, PlaybackStatus.paused);

      final rowPlay = find.descendant(
        of: find.byType(CustomScrollView).first,
        matching: find.byTooltip('Play'),
      );
      expect(rowPlay, findsOneWidget);
      await tester.tap(rowPlay);
      await tester.pumpAndSettle();
      expect(playback.state.status, PlaybackStatus.playing);
      expect(engine.openedPaths, [audioFile.path]);

      // Telegram setup is available from Settings, not the library.
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Connect Telegram'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Connect Telegram'));
      await tester.pumpAndSettle();
      expect(session.startCalls, 1);
      expect(find.text('Telegram API ID'), findsOneWidget);

      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();

      // Settings still exposes folders and language switching.
      expect(find.text('Local folders'), findsOneWidget);
      expect(find.text('Language'), findsOneWidget);

      await tester.ensureVisible(find.text('Русский'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Русский'));
      await tester.pumpAndSettle();
      expect(find.text('Настройки'), findsWidgets);

      await tester.ensureVisible(find.text('English'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('English'));
      await tester.pumpAndSettle();
      expect(find.text('Settings'), findsWidgets);

      // Settings includes the About section and app version.
      await tester.ensureVisible(find.text('About'));
      await tester.pumpAndSettle();
      expect(find.text('Version'), findsOneWidget);

      expect(playback.state.status, PlaybackStatus.playing);
      expect(playback.state.track?.title, 'Local Breeze');

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.runAsync(() => localLibrary!.close());
    },
  );

  for (final (size, kind) in [
    (const Size(1280, 800), PointerDeviceKind.mouse),
    (const Size(390, 844), PointerDeviceKind.touch),
  ]) {
    testWidgets('long-press selection removes only catalog entries ($kind)', (
      tester,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final dir = Directory.systemTemp.createTempSync('sone_selection_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final music = Directory('${dir.path}/Music')..createSync();
      final files = [
        for (final title in ['First track', 'Second track', 'Third track'])
          File('${music.path}/$title.mp3')..writeAsStringSync(title),
      ];
      final local = (await tester.runAsync(() async {
        final library = LocalLibraryController.openSync(
          databasePath: '${dir.path}/local.sqlite',
          defaultFolders: [
            LocalFolder(path: music.path, label: 'Music', addedAtMs: 0),
          ],
        );
        await library.rescan();
        return library;
      }))!;
      final engine = _FakeAudioEngine();
      await tester.pumpWidget(
        SoneApp(playback: PlaybackController(engine), localLibrary: local),
      );
      await tester.pumpAndSettle();

      final first = find.text('First track');
      final second = find.text('Second track');
      final third = find.text('Third track');
      final actions = find.byKey(const ValueKey('local-library-selection'));
      final deleteMenu = find.byKey(const ValueKey('selection-delete-menu'));
      final remove = find.byKey(const ValueKey('remove-local-tracks'));
      final firstYBefore = tester.getTopLeft(first).dy;

      await tester.longPress(first, kind: kind);
      await tester.pumpAndSettle();
      expect(actions, findsOneWidget);
      expect(tester.getTopLeft(first).dy, firstYBefore);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(actions, findsNothing);
      expect(first, findsOneWidget);

      await tester.longPress(first, kind: kind);
      await tester.pumpAndSettle();
      await tester.tap(second, kind: kind);
      await tester.pumpAndSettle();
      await tester.tap(deleteMenu);
      await tester.pumpAndSettle();
      await tester.tap(remove);
      await tester.pumpAndSettle();

      expect(first, findsNothing);
      expect(second, findsNothing);
      expect(third, findsOneWidget);
      expect(engine.openedPaths, isEmpty);
      for (final file in files) {
        expect(file.existsSync(), isTrue);
      }

      await tester.runAsync(() async {
        final finished = Completer<void>();
        void onScanChanged() {
          if (!local.scanning && !finished.isCompleted) finished.complete();
        }

        local.addListener(onScanChanged);
        try {
          await tester.tap(find.byTooltip('Rescan local folders'));
          await finished.future.timeout(const Duration(seconds: 5));
        } finally {
          local.removeListener(onScanChanged);
        }
      });
      await tester.pumpAndSettle();
      expect(first, findsOneWidget);
      expect(second, findsOneWidget);
      expect(third, findsOneWidget);

      await tester.longPress(first, kind: kind);
      await tester.pumpAndSettle();
      final delete = find.byKey(const ValueKey('delete-local-files'));
      final confirmation = find.byKey(
        const ValueKey('delete-local-files-confirmation'),
      );
      await tester.tap(deleteMenu);
      await tester.pumpAndSettle();
      await tester.tap(delete);
      await tester.pumpAndSettle();
      expect(confirmation, findsOneWidget);
      expect(files.first.existsSync(), isTrue);
      await tester.tap(find.byKey(const ValueKey('cancel-delete-local-files')));
      await tester.pumpAndSettle();
      expect(confirmation, findsNothing);
      expect(files.first.existsSync(), isTrue);
      expect(first, findsOneWidget);

      await tester.runAsync(() async {
        final finished = Completer<void>();
        void onTracksChanged() {
          if (!finished.isCompleted && local.tracks.length == 2) {
            finished.complete();
          }
        }

        local.addListener(onTracksChanged);
        try {
          await tester.tap(deleteMenu);
          await tester.pumpAndSettle();
          await tester.tap(delete);
          await tester.pumpAndSettle();
          await tester.tap(
            find.byKey(const ValueKey('confirm-delete-local-files')),
          );
          await finished.future.timeout(const Duration(seconds: 5));
        } finally {
          local.removeListener(onTracksChanged);
        }
      });
      await tester.pumpAndSettle();
      expect(files.first.existsSync(), isFalse);
      expect(first, findsNothing);
      expect(second, findsOneWidget);
      expect(third, findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(local.close);
    });
  }

  testWidgets(
    'phone layout puts Settings in bottom nav, floats search on scroll, and scales whole MiniPlayer on press',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final dir = Directory.systemTemp.createTempSync('sone_shell_phone_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final downloads = Directory('${dir.path}/Downloads')..createSync();
      for (var i = 1; i <= 20; i++) {
        File('${downloads.path}/track_$i.mp3').writeAsStringSync('audio');
      }

      final samplePng = Uint8List.fromList([
        0x89,
        0x50,
        0x4E,
        0x47,
        0x0D,
        0x0A,
        0x1A,
        0x0A,
        0x00,
        0x00,
        0x00,
        0x0D,
        0x49,
        0x48,
        0x44,
        0x52,
        0x00,
        0x00,
        0x00,
        0x01,
        0x00,
        0x00,
        0x00,
        0x01,
        0x08,
        0x02,
        0x00,
        0x00,
        0x00,
        0x90,
        0x77,
        0x53,
        0xDE,
        0x00,
        0x00,
        0x00,
        0x0C,
        0x49,
        0x44,
        0x41,
        0x54,
        0x08,
        0xD7,
        0x63,
        0xF8,
        0xCF,
        0xC0,
        0x00,
        0x00,
        0x03,
        0x01,
        0x01,
        0x00,
        0x18,
        0xDD,
        0x8D,
        0xB0,
        0x00,
        0x00,
        0x00,
        0x00,
        0x49,
        0x45,
        0x4E,
        0x44,
        0xAE,
        0x42,
        0x60,
        0x82,
        ...List<int>.filled(220, 0),
      ]);

      final localLibrary = await tester.runAsync(() async {
        final lib = LocalLibraryController.openSync(
          databasePath: '${dir.path}/local.sqlite',
          defaultFolders: [
            LocalFolder(path: downloads.path, label: 'Downloads', addedAtMs: 0),
          ],
          remoteArtworkNetwork: true,
          remoteHttpGet: (uri) async {
            if (uri.host == 'itunes.apple.com') {
              return (
                statusCode: 200,
                body: Uint8List.fromList(
                  utf8.encode(
                    jsonEncode({
                      'results': [
                        {
                          'artistName': 'Sone Artist',
                          'collectionName': 'Phone Album',
                          'artworkUrl100':
                              'https://cdn.example/cover100x100bb.png',
                        },
                      ],
                    }),
                  ),
                ),
              );
            }
            if (uri.host == 'cdn.example') {
              return (statusCode: 200, body: samplePng);
            }
            return (statusCode: 404, body: Uint8List(0));
          },
          readMetadata: (path) async {
            final name = path.split('/').last.replaceAll('.mp3', '');
            return AudioMetadata(
              title: 'Song $name',
              artist: 'Sone Artist',
              album: 'Phone Album',
              duration: const Duration(seconds: 95),
            );
          },
        );
        await lib.rescan();
        return lib;
      });

      final playback = PlaybackController(
        _FakeAudioEngine(),
        advanceOnEnd: true,
      );
      final session = _StubSession();

      await tester.pumpWidget(
        SoneApp(
          playback: playback,
          localLibrary: localLibrary,
          session: session,
        ),
      );
      await tester.pumpAndSettle();

      // The compact layout keeps navigation below and scan beside the library title.
      expect(find.text('Settings'), findsOneWidget);
      expect(find.text('Search'), findsOneWidget);
      expect(find.text('Recent'), findsNothing);
      expect(find.text('Collections'), findsNothing);
      expect(find.byTooltip('About'), findsNothing);
      expect(find.byTooltip('Add folder'), findsNothing);
      final rescanBtn = find.byTooltip('Rescan local folders');
      expect(rescanBtn, findsOneWidget);
      expect(
        tester.getCenter(rescanBtn).dx,
        greaterThan(tester.getCenter(find.text('My Music')).dx),
      );

      // Scrolling down floats the search field.
      expect(
        find.byWidgetPredicate(
          (widget) => widget is SoneSearchField && widget.floating,
        ),
        findsNothing,
      );
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -420));
      await tester.pumpAndSettle();
      final floatingSearch = find.byWidgetPredicate(
        (widget) => widget is SoneSearchField && widget.floating,
      );
      expect(floatingSearch, findsOneWidget);

      // Focusing floating search and scrolling back to the top collapses it back inline.
      await tester.tap(floatingSearch);
      await tester.pumpAndSettle();
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 500));
      await tester.pumpAndSettle();
      expect(floatingSearch, findsNothing);

      // Scroll down again to pick a track cleanly below the floating search bar.
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -420));
      await tester.pumpAndSettle();

      // Play a visible track and verify MiniPlayer floats and animates the whole block on press.
      await tester.tap(find.textContaining('Song track_').at(4));
      await tester.pumpAndSettle();
      final miniPlayer = find.byType(MiniPlayer);
      expect(miniPlayer, findsOneWidget);
      for (var i = 0; i < 15; i++) {
        if (find
            .descendant(of: miniPlayer, matching: find.byType(Image))
            .evaluate()
            .isNotEmpty) {
          break;
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();

      expect(
        find.descendant(of: miniPlayer, matching: find.byType(Image)),
        findsWidgets,
      );
      final pressScaleFinder = find
          .descendant(of: miniPlayer, matching: find.byType(SonePressScale))
          .first;
      expect(tester.widget<SonePressScale>(pressScaleFinder).pressed, isFalse);

      final gesture = await tester.startGesture(
        tester.getCenter(
          find.descendant(of: miniPlayer, matching: find.text('Sone Artist')),
        ),
      );
      await tester.pump();
      expect(tester.widget<SonePressScale>(pressScaleFinder).pressed, isTrue);
      await gesture.cancel();
      await tester.pumpAndSettle();
      expect(tester.widget<SonePressScale>(pressScaleFinder).pressed, isFalse);

      // Opening NowPlayingPage shows no back button, places seek slider inline
      // with elapsed and total labels, renders cover images cleanly, and closes on swipe down.
      await tester.tap(
        find.descendant(of: miniPlayer, matching: find.text('Sone Artist')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(NowPlayingPage), findsOneWidget);
      final pageSlider = find.descendant(
        of: find.byType(NowPlayingPage),
        matching: find.byType(Slider),
      );
      final pageTotal = find.descendant(
        of: find.byType(NowPlayingPage),
        matching: find.text('2:00'),
      );
      expect(pageSlider, findsOneWidget);
      expect(pageTotal, findsOneWidget);
      expect(
        (tester.getCenter(pageSlider).dy - tester.getCenter(pageTotal).dy)
            .abs(),
        lessThan(4),
      );
      expect(
        find.descendant(
          of: find.byType(NowPlayingPage),
          matching: find.byType(Image),
        ),
        findsWidgets,
      );
      expect(find.byTooltip('Back'), findsNothing);
      await tester.tap(find.byTooltip('Queue'));
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
      await tester.pumpAndSettle();
      expect(find.byType(Image), findsWidgets);
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      await tester.drag(find.byType(NowPlayingPage), const Offset(0, 320));
      await tester.pumpAndSettle();
      expect(find.byType(NowPlayingPage), findsNothing);

      // Tapping Search opens the placeholder SearchView.
      await tester.tap(find.text('Search'));
      await tester.pumpAndSettle();
      expect(find.byType(SearchView), findsOneWidget);

      // Tapping Settings in bottom navigation shows Playback (crossfade),
      // artwork toggle, and About section.
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      expect(find.text('Playback'), findsOneWidget);
      expect(find.text('Crossfade'), findsOneWidget);
      await tester.ensureVisible(find.text('Fetch missing cover art'));
      await tester.pumpAndSettle();
      expect(localLibrary!.remoteArtworkEnabled, isTrue);
      final artworkSwitch = find.descendant(
        of: find.ancestor(
          of: find.text('Fetch missing cover art'),
          matching: find.byType(Row),
        ),
        matching: find.byType(Switch),
      );
      await tester.tap(artworkSwitch);
      await tester.pumpAndSettle();
      expect(localLibrary.remoteArtworkEnabled, isFalse);

      await tester.ensureVisible(find.text('About'));
      await tester.pumpAndSettle();
      expect(find.text('Version'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.runAsync(() => localLibrary.close());
    },
  );

  testWidgets('ducking volume previews live and persists on release', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('sone_ducking_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final dbPath = '${dir.path}/local.sqlite';
    final local = LocalLibraryController.openSync(databasePath: dbPath);
    final engine = _FakeAudioEngine();
    final focus = DesktopAudioFocus();
    final playback = PlaybackController(engine, focus: focus);
    final model = ShellController(playback: playback, localLibrary: local);

    await playback.setVolume(0.8);
    await playback.setQueue([
      PlayableTrack(
        const Track(
          chatId: -1,
          messageId: 1,
          title: 'Ducking Test',
          artist: 'Tester',
          duration: Duration(minutes: 2),
        ),
        () async => '/tmp/ducking_test.mp3',
      ),
    ]);
    focus.update(true);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: buildSoneTheme(),
        home: Scaffold(
          body: SettingsView(model: model, localLibrary: local, compact: false),
        ),
      ),
    );
    final slider = find.byKey(const ValueKey('ducking-volume-slider'));
    await tester.ensureVisible(slider);
    await tester.pumpAndSettle();
    final control = tester.widget<Slider>(slider);
    expect(control.value, 70);
    expect(control.min, 0);
    expect(control.max, 100);
    expect(local.duckingVolumePercent, isNull);
    expect(engine.volume, closeTo(0.56, 1e-9));

    final bounds = tester.getRect(slider);
    final drag = await tester.startGesture(bounds.center);
    await drag.moveBy(const Offset(-40, 0));
    await drag.moveTo(Offset(bounds.left + 1, bounds.center.dy));
    await tester.pump();
    expect(tester.widget<Slider>(slider).value, 0);
    expect(engine.volume, 0);
    expect(playback.state.volume, 0.8);
    expect(local.duckingVolumePercent, isNull);

    await drag.up();
    await tester.pumpAndSettle();
    expect(local.duckingVolumePercent, 0);

    final actions = find.descendant(
      of: slider,
      matching: find.byType(FocusableActionDetector),
    );
    tester.widget<FocusableActionDetector>(actions).focusNode!.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(tester.widget<Slider>(slider).value, 1);
    expect(local.duckingVolumePercent, 1);
    expect(engine.volume, closeTo(0.008, 1e-9));

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(tester.widget<Slider>(slider).value, 0);
    expect(local.duckingVolumePercent, 0);

    await tester.pumpWidget(const SizedBox.shrink());
    model.dispose();
    unawaited(playback.dispose());
    await tester.pump();
    await local.close();
    final reopened = LocalLibraryController.openSync(databasePath: dbPath);
    final restarted = PlaybackController(
      _FakeAudioEngine(),
      focus: DesktopAudioFocus(),
    );
    final restartedModel = ShellController(
      playback: restarted,
      localLibrary: reopened,
    );
    expect(restarted.duckingVolumePercent, 0);
    restartedModel.dispose();
    unawaited(restarted.dispose());
    await tester.pump();
    await reopened.close();
  });

  testWidgets('ducking slider exposes the Android default in Russian', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final playback = PlaybackController(
      _FakeAudioEngine(),
      focus: AndroidAudioFocus(),
    );
    final model = ShellController(playback: playback);

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: buildSoneTheme(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: const TextScaler.linear(1.5)),
          child: child!,
        ),
        home: Scaffold(body: SettingsView(model: model, compact: true)),
      ),
    );
    final slider = find.byKey(const ValueKey('ducking-volume-slider'));
    await tester.ensureVisible(slider);
    await tester.pumpAndSettle();

    expect(tester.widget<Slider>(slider).value, 20);
    final label = find.bySemanticsLabel(
      AppLocalizations.of(tester.element(slider)).duckingVolumeTitle,
    );
    expect(label, findsOneWidget);
    expect(tester.getSemantics(label).getSemanticsData().value, '20%');
    await tester.pumpWidget(const SizedBox.shrink());
    model.dispose();
    unawaited(playback.dispose());
    await tester.pump();
  });

  testWidgets(
    'seek bar holds target position across delayed seek without jumping back',
    (tester) async {
      final engine = _DelayedSeekAudioEngine();
      final playback = PlaybackController(engine, advanceOnEnd: true);
      final track = Track(
        chatId: -1,
        messageId: 1,
        title: 'Seek Test',
        artist: 'Tester',
        duration: const Duration(seconds: 100),
      );
      await playback.setQueue([
        PlayableTrack(track, () async => '/tmp/seek_test.mp3'),
      ], play: true);

      final model = ShellController(playback: playback);

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 360,
                height: 600,
                child: ListenableBuilder(
                  listenable: model,
                  builder: (context, _) => NowPlayingPanel(model: model),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final sliderFinder = find.byType(Slider);
      final slider = tester.widget<Slider>(sliderFinder);
      slider.onChangeStart?.call(60000);
      slider.onChanged?.call(60000);
      slider.onChangeEnd?.call(60000);
      await tester.pump();

      // Even if engine emits an old position tick before finishing async seek,
      // the slider holds near 60s instead of snapping back to 5s.
      engine.emitPosition(const Duration(seconds: 5));
      await tester.pump();
      expect(tester.widget<Slider>(sliderFinder).value, 60000);

      // Completing the async seek releases the lock smoothly at the target.
      engine.completeSeek(const Duration(seconds: 60));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.widget<Slider>(sliderFinder).value, 60000);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      model.dispose();
      unawaited(playback.dispose());
    },
  );

  testWidgets(
    'creates playlists, opens Spotify-style playlist view, edits metadata, and reviews duplicates',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final dir = Directory.systemTemp.createTempSync('sone_features_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final musicDir = Directory('${dir.path}/Music')..createSync();
      final dupDir = Directory('${dir.path}/Downloads')..createSync();
      final trackA = File('${musicDir.path}/alpha_hq.mp3')
        ..writeAsBytesSync(List<int>.generate(1024, (i) => i % 251));
      File(
        '${dupDir.path}/alpha.mp3',
      ).writeAsBytesSync(List<int>.generate(600, (i) => (i * 3) % 251));

      final localLibrary = await tester.runAsync(() async {
        final lib = LocalLibraryController.openSync(
          databasePath: '${dir.path}/local.sqlite',
          defaultFolders: [
            LocalFolder(path: musicDir.path, label: 'Music', addedAtMs: 0),
            LocalFolder(path: dupDir.path, label: 'Downloads', addedAtMs: 0),
          ],
          readMetadata: (path) async => AudioMetadata(
            title: 'Alpha',
            artist: 'Sone',
            album: '',
            duration: Duration(seconds: path.contains('hq') ? 120 : 121),
          ),
        );
        await lib.rescan();
        return lib;
      });

      final playback = PlaybackController(
        _FakeAudioEngine(),
        advanceOnEnd: true,
      );
      await tester.pumpWidget(
        SoneApp(playback: playback, localLibrary: localLibrary),
      );
      await tester.pumpAndSettle();

      // Duplicates notice banner appears and review sheet hides extra copy.
      expect(find.byType(DuplicatesNoticeBanner), findsOneWidget);
      await tester.tap(find.text('Review'));
      await tester.pumpAndSettle();
      expect(find.text('Possible duplicates'), findsOneWidget);
      await tester.tap(find.text('Hide other copies'));
      await tester.pumpAndSettle();
      expect(find.byType(DuplicatesNoticeBanner), findsNothing);
      expect(localLibrary!.tracks.length, 1);
      expect(localLibrary.tracks.single.localPath, trackA.path);

      // Edit track metadata from row actions menu.
      await tester.tap(find.byTooltip('Track actions'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit metadata'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'Title'),
        'Alpha Remastered',
      );
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.text('Alpha Remastered'), findsOneWidget);

      // Switch to Playlists chip, create a playlist, and open Spotify-style detail header.
      final playlistsChip = find.text('Playlists');
      await tester.ensureVisible(playlistsChip);
      await tester.tap(playlistsChip);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Create playlist'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(TextField),
        ),
        'Focus Mix',
      );
      await tester.tap(find.text('Create'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Focus Mix'));
      await tester.pumpAndSettle();
      expect(find.byType(PlaylistDetailPage), findsOneWidget);
      expect(find.byType(PlaylistDetailHeader), findsOneWidget);
      expect(find.text('Back to playlists'), findsNothing);
      await tester.tap(find.text('Add tracks'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Alpha Remastered'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(find.text('Alpha Remastered'), findsOneWidget);

      // Header Play toggles to Pause while active and pauses on second tap;
      // Shuffle starts/toggles shuffle mode cleanly.
      final headerPlay = find.descendant(
        of: find.byType(PlaylistDetailHeader),
        matching: find.byIcon(Icons.play_arrow_rounded),
      );
      expect(headerPlay, findsOneWidget);
      await tester.tap(headerPlay);
      await tester.pumpAndSettle();
      expect(playback.state.status, PlaybackStatus.playing);
      final headerPause = find.descendant(
        of: find.byType(PlaylistDetailHeader),
        matching: find.byIcon(Icons.pause_rounded),
      );
      expect(headerPause, findsOneWidget);
      await tester.tap(headerPause);
      await tester.pumpAndSettle();
      expect(playback.state.status, PlaybackStatus.paused);
      expect(headerPlay, findsOneWidget);

      final headerShuffle = find.descendant(
        of: find.byType(PlaylistDetailHeader),
        matching: find.byIcon(Icons.shuffle_rounded),
      );
      await tester.tap(headerShuffle);
      await tester.pumpAndSettle();
      expect(playback.state.shuffle, isTrue);

      // Swiping down dismisses PlaylistDetailPage back to the playlists list.
      await tester.drag(find.byType(PlaylistDetailPage), const Offset(0, 320));
      await tester.pumpAndSettle();
      expect(find.byType(PlaylistDetailPage), findsNothing);
      expect(find.text('Focus Mix'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.runAsync(() => localLibrary.close());
    },
  );

  testWidgets(
    'phone album and artist sheets preserve origin and anchor the wordmark',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      tester.view.padding = const FakeViewPadding(top: 24);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPadding);

      final dir = Directory.systemTemp.createTempSync('sone_group_sheets_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final music = Directory('${dir.path}/Music')..createSync();
      const first = 'A Signal';
      const second = 'B Echo';
      const album = 'City Routes';
      const artist = 'Transit';
      for (final title in [
        first,
        second,
        for (var i = 0; i < 16; i++) 'Extra track $i',
      ]) {
        File('${music.path}/$title.mp3').writeAsStringSync(title);
      }
      final local = (await tester.runAsync(() async {
        final library = LocalLibraryController.openSync(
          databasePath: '${dir.path}/local.sqlite',
          defaultFolders: [
            LocalFolder(path: music.path, label: 'Music', addedAtMs: 0),
          ],
          readMetadata: (path) async {
            final title = path.split('/').last.split('.').first;
            return AudioMetadata(
              title: title,
              artist: artist,
              album: title == first || title == second ? album : 'Side Routes',
              duration: const Duration(minutes: 2),
            );
          },
        );
        await library.setRemoteArtworkEnabled(false);
        await library.rescan();
        return library;
      }))!;
      final playback = PlaybackController(_FakeAudioEngine());
      const captureKey = ValueKey('group-sheet-brand-capture');
      await tester.pumpWidget(
        RepaintBoundary(
          key: captureKey,
          child: SoneApp(playback: playback, localLibrary: local),
        ),
      );
      await tester.pumpAndSettle();

      final model = tester.widget<LibraryView>(find.byType(LibraryView)).model;
      final sheet = find.byType(SoneSwipeDismissSheet);
      final detailList = find.descendant(
        of: sheet,
        matching: find.byType(CustomScrollView),
      );
      final mark = find.byType(SoneMark, skipOffstage: false);
      final wordmark = find.text('Sone', skipOffstage: false);
      (Offset, Offset) brand() =>
          (tester.getTopLeft(mark), tester.getTopLeft(wordmark));
      final initialBrand = brand();
      Future<List<int>> paintedBrand() async {
        final region = tester
            .getRect(mark)
            .expandToInclude(tester.getRect(wordmark));
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(captureKey),
        );
        return (await tester.runAsync(() async {
          final image = await boundary.toImage();
          try {
            final pixels = (await image.toByteData())!;
            return [
              for (var y = region.top.floor(); y < region.bottom.ceil(); y++)
                for (var x = region.left.floor(); x < region.right.ceil(); x++)
                  pixels.getUint32((y * image.width + x) * 4),
            ];
          } finally {
            image.dispose();
          }
        }))!;
      }

      final initialPaint = await paintedBrand();
      Offset handle() =>
          tester.getTopLeft(sheet) +
          Offset(tester.getSize(sheet).width / 2, 10);

      // The collection is reached through the actual inline library search.
      final search = find.byType(TextField);
      await tester.enterText(search, 'Signal');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(model.query, 'Signal');
      await tester.tap(find.text('Albums'));
      await tester.pumpAndSettle();
      expect(model.mode, CollectionMode.albums);
      expect(model.visibleTracks.map((track) => track.title), [first]);
      final underlay = tester.element(find.byType(CustomScrollView));
      final headerBottom = tester.getTopLeft(find.byType(CustomScrollView)).dy;
      final albumTile = find.byKey(const ValueKey('$artist\u0000$album'));
      expect(albumTile, findsOneWidget);
      final albumLabel = find.descendant(
        of: albumTile,
        matching: find.text(album),
      );
      await tester.ensureVisible(albumLabel);
      await tester.pumpAndSettle();
      await tester.tap(albumLabel.hitTestable());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      final enteringY = tester.getTopLeft(detailList).dy;
      await tester.pump(const Duration(milliseconds: 100));
      final halfwayY = tester.getTopLeft(detailList).dy;
      expect(brand(), initialBrand);
      await tester.pumpAndSettle();
      final restingY = tester.getTopLeft(detailList).dy;
      expect(enteringY, greaterThan(halfwayY));
      expect(halfwayY, greaterThan(restingY));
      expect(model.section, LibrarySection.library);
      expect(model.mode, CollectionMode.albums);
      expect(tester.getTopLeft(sheet).dy, headerBottom);
      expect(brand(), initialBrand);
      expect(await paintedBrand(), initialPaint);

      // Detail playback uses the complete album in catalog order, not the
      // underlay's filtered list (which contains only the first track).
      await tester.tap(find.descendant(of: sheet, matching: find.text(first)));
      await tester.pumpAndSettle();
      expect(playback.state.upcoming.map((track) => track.title), [second]);

      await tester.drag(detailList, const Offset(0, 65));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(detailList).dy, restingY);

      // Local selection consumes the first dismissal and the sheet snaps back.
      await tester.longPress(
        find.descendant(of: sheet, matching: find.text(second)),
      );
      await tester.pumpAndSettle();
      final selection = find.byKey(const ValueKey('local-library-selection'));
      expect(selection, findsOneWidget);
      await tester.dragFrom(handle(), const Offset(0, 260));
      await tester.pumpAndSettle();
      expect(selection, findsNothing);
      expect(tester.getTopLeft(detailList).dy, restingY);

      // The album fits entirely on screen but still accepts a top-edge drag.
      await tester.drag(detailList, const Offset(0, 280));
      await tester.pumpAndSettle();
      expect(sheet, findsNothing);
      expect(tester.element(find.byType(CustomScrollView)), same(underlay));
      expect(brand(), initialBrand);
      expect(tester.widget<TextField>(search).controller!.text, 'Signal');
      expect(model.mode, CollectionMode.albums);
      await tester.tap(albumLabel.hitTestable());
      await tester.pumpAndSettle();
      expect(sheet, findsOneWidget);
      await tester.tap(find.descendant(of: sheet, matching: find.text('Back')));
      await tester.pumpAndSettle();
      expect(sheet, findsNothing);

      // Enter a source via the sidebar, then narrow the workspace to phone.
      tester.view.physicalSize = const Size(1280, 844);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Music'));
      await tester.pumpAndSettle();
      tester.view.physicalSize = const Size(390, 844);
      await tester.pumpAndSettle();
      expect(find.byTooltip('Add folder'), findsOneWidget);
      expect(brand(), initialBrand);
      final source = local.folders.single.sourceKey;
      await tester.tap(find.text('Artists'));
      await tester.pumpAndSettle();
      final sourceUnderlay = tester.element(find.byType(CustomScrollView));
      final sourceHeaderBottom = tester
          .getTopLeft(find.byType(CustomScrollView))
          .dy;
      final artistTile = find.byKey(const ValueKey(artist));
      final artistLabel = find.descendant(
        of: artistTile,
        matching: find.text(artist),
      );
      await tester.tap(artistLabel.hitTestable());
      await tester.pumpAndSettle();
      expect(brand(), initialBrand);
      expect(tester.getTopLeft(sheet).dy, sourceHeaderBottom);
      expect(await paintedBrand(), initialPaint);
      expect(model.sectionValue, source);
      await tester.drag(detailList, const Offset(0, -350));
      await tester.pumpAndSettle();
      await tester.drag(detailList, const Offset(0, 80));
      await tester.pumpAndSettle();
      expect(
        tester.widget<CustomScrollView>(detailList).controller!.offset,
        greaterThan(0),
      );
      final artistRestingY = tester.getTopLeft(detailList).dy;
      final swipe = await tester.startGesture(handle());
      await swipe.moveBy(const Offset(0, 40));
      await tester.pump(const Duration(milliseconds: 30));
      await swipe.moveBy(const Offset(0, 70));
      await tester.pump();
      expect(tester.getTopLeft(detailList).dy, greaterThan(artistRestingY));
      expect(await paintedBrand(), initialPaint);
      await swipe.moveBy(const Offset(0, 170));
      await swipe.up();
      await tester.pumpAndSettle();
      expect(sheet, findsNothing);
      expect(
        tester.element(find.byType(CustomScrollView)),
        same(sourceUnderlay),
      );
      expect(brand(), initialBrand);
      expect(model.section, LibrarySection.source);
      expect(model.sectionValue, source);
      expect(model.mode, CollectionMode.artists);

      await tester.tap(artistLabel.hitTestable());
      await tester.pumpAndSettle();
      expect(sheet, findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(sheet, findsNothing);
      expect(artistTile, findsOneWidget);
      expect(brand(), initialBrand);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.runAsync(() => local.close());
    },
  );

  testWidgets(
    'Artists tab groups featured tracks under each artist and Albums uses albumArtist',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final dir = Directory.systemTemp.createTempSync('sone_multi_artist_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final music = Directory('${dir.path}/Music')..createSync();
      final f1 = File('${music.path}/01.mp3')..writeAsStringSync('a');
      final f2 = File('${music.path}/02.mp3')..writeAsStringSync('b');
      File('${music.path}/03.mp3').writeAsStringSync('c');

      final local = LocalLibraryController.openSync(
        databasePath: '${dir.path}/local.sqlite',
        defaultFolders: [
          LocalFolder(path: music.path, label: 'Music', addedAtMs: 0),
        ],
        readMetadata: (path) async {
          if (path == f1.path) {
            return const AudioMetadata(
              title: 'Solo Cut',
              artist: 'Artist A',
              album: 'Joint Album',
              albumArtist: 'Artist A',
              duration: Duration(seconds: 120),
            );
          }
          if (path == f2.path) {
            return const AudioMetadata(
              title: 'Collab Cut',
              artist: 'Artist A feat. Artist B',
              album: 'Joint Album',
              albumArtist: 'Artist A',
              duration: Duration(seconds: 130),
            );
          }
          return const AudioMetadata(
            title: 'Guest Verse (ft. Artist C)',
            artist: 'Artist B',
            album: 'Other Album',
            duration: Duration(seconds: 140),
          );
        },
      );
      final playback = PlaybackController(_FakeAudioEngine());
      await tester.runAsync(local.rescan);
      await tester.pumpWidget(SoneApp(playback: playback, localLibrary: local));
      await tester.pumpAndSettle();

      // Albums tab merges tracks sharing albumArtist into one album card.
      await tester.tap(find.text('Albums'));
      await tester.pumpAndSettle();
      expect(find.text('Joint Album'), findsOneWidget);
      expect(find.text('Other Album'), findsOneWidget);

      // Artists tab splits credits without creating an "Artist A feat. Artist B" card.
      await tester.tap(find.text('Artists'));
      await tester.pumpAndSettle();
      expect(find.text('Artist A feat. Artist B'), findsNothing);
      expect(find.text('Artist A'), findsOneWidget);
      expect(find.text('Artist B'), findsOneWidget);
      expect(find.text('Artist C'), findsOneWidget);

      // Opening Artist B shows both tracks while preserving the full display credit.
      await tester.tap(find.text('Artist B'));
      await tester.pumpAndSettle();
      expect(find.text('Collab Cut'), findsOneWidget);
      expect(find.text('Guest Verse (ft. Artist C)'), findsOneWidget);
      expect(find.text('Artist A feat. Artist B'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.runAsync(local.close);
    },
  );

  testWidgets(
    'Update section hides bar while checking and shows percentage and MB during APK download',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      const totalBytes = 10 * 1024 * 1024;
      final checkGate = Completer<GitHubRelease?>();
      final downloadGate = Completer<String>();
      late ValueChanged<int> reportProgress;

      final updates = UpdateController(
        installedVersion: () async => '1.0.0',
        latestRelease: () => checkGate.future,
        openReleasePage: (_) async => true,
        android: (
          download: (asset, onProgress) {
            reportProgress = onProgress;
            return downloadGate.future;
          },
          install: (_, _) async => AndroidInstallResult.opened,
        ),
      );

      final playback = PlaybackController(_FakeAudioEngine());
      await tester.pumpWidget(
        SoneApp(playback: playback, demo: true, updates: updates),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Settings'));
      await tester.pump();
      await tester.pump();
      await tester.ensureVisible(find.text('About'));
      await tester.pump();

      expect(find.text('1.0.0'), findsOneWidget);

      // Checking updates shows status text and spinning refresh, without a progress bar.
      expect(find.text('Checking GitHub for updates…'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.byType(FractionallySizedBox), findsNothing);

      final release = parseGitHubRelease({
        'tag_name': 'v2.0.0',
        'draft': false,
        'prerelease': false,
        'published_at': '2026-12-03T12:00:00Z',
        'html_url': 'https://github.com/0x0FACED/sone/releases/tag/v2.0.0',
        'assets': [
          {
            'name': 'sone-v2.0.0-android.apk',
            'state': 'uploaded',
            'size': totalBytes,
            'digest':
                'sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
            'browser_download_url':
                'https://github.com/0x0FACED/sone/releases/download/v2.0.0/sone-v2.0.0-android.apk',
          },
        ],
      });
      checkGate.complete(release);
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('Download APK'));
      await tester.tap(find.text('Download APK'));
      await tester.pump();

      expect(find.text('Downloading and verifying the APK…'), findsOneWidget);
      expect(find.text('0.0 / 10.0 MB'), findsOneWidget);
      expect(find.text('0%'), findsOneWidget);
      expect(find.byType(FractionallySizedBox), findsOneWidget);

      reportProgress(totalBytes ~/ 2);
      await tester.pumpAndSettle();
      expect(find.text('5.0 / 10.0 MB'), findsOneWidget);
      expect(find.text('50%'), findsOneWidget);
      expect(
        tester
            .widget<FractionallySizedBox>(find.byType(FractionallySizedBox))
            .widthFactor,
        closeTo(0.5, 0.01),
      );

      downloadGate.complete('/tmp/sone.apk');
      await tester.pumpAndSettle();
      expect(find.text('Install update'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      unawaited(playback.dispose());
      await tester.pump();
    },
  );

  testWidgets('About header marks preview builds alongside the version', (
    tester,
  ) async {
    final updates = UpdateController(
      installedVersion: () async => '2.1.2',
      latestRelease: () async => null,
      openReleasePage: (_) async => true,
      previewBuild: true,
    );
    final playback = PlaybackController(_FakeAudioEngine());
    final model = ShellController(playback: playback);
    addTearDown(() {
      model.dispose();
      updates.dispose();
      unawaited(playback.dispose());
    });

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: buildSoneTheme(),
        home: Scaffold(
          body: SettingsView(model: model, updates: updates, compact: false),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('2.1.2 (Preview)'));
    expect(find.text('2.1.2 (Preview)'), findsOneWidget);
  });

  testWidgets(
    'track menu Share copies file on desktop and invokes native share on Android',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('sone_shell_share_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final musicDir = Directory('${dir.path}/Music')..createSync();
      final songFile = File('${musicDir.path}/Daft Punk - Instant Crush.mp3')
        ..writeAsStringSync('audio');

      final local = LocalLibraryController.openSync(
        databasePath: '${dir.path}/local.sqlite',
        defaultFolders: [
          LocalFolder(path: musicDir.path, label: 'Music', addedAtMs: 0),
        ],
      );
      await tester.runAsync(local.rescan);
      final playback = PlaybackController(
        _FakeAudioEngine(),
        advanceOnEnd: true,
      );

      String? desktopSharedPath;
      String? androidSharedPath;
      Future<void> pumpShell({required bool android}) async {
        debugDefaultTargetPlatformOverride = android
            ? TargetPlatform.android
            : TargetPlatform.linux;
        tester.view.physicalSize = android
            ? const Size(390, 844)
            : const Size(1100, 760);
        tester.view.devicePixelRatio = 1.0;
        await tester.pumpWidget(
          SoneApp(
            key: ValueKey(android),
            playback: playback,
            localLibrary: local,
            onShareFile: (path, {title, artist, forceCleanCopy = false}) async {
              if (android) {
                androidSharedPath = path;
              } else {
                desktopSharedPath = path;
              }
              return true;
            },
          ),
        );
        await tester.pumpAndSettle();
      }

      try {
        // Desktop: invokes onShareFile (copies file to OS clipboard) and shows SnackBar.
        await pumpShell(android: false);
        final menuButton = find.byIcon(Icons.more_horiz_rounded).first;
        await tester.tap(menuButton);
        await tester.pumpAndSettle();
        expect(find.byIcon(Icons.share_outlined), findsOneWidget);
        await tester.tap(find.text('Share'));
        await tester.pumpAndSettle();
        // When both LAN drop and system share are available, pick system share.
        final systemShare = find.text('Share');
        if (systemShare.evaluate().isNotEmpty) {
          await tester.tap(systemShare.last);
          await tester.pumpAndSettle();
        }
        expect(desktopSharedPath, songFile.path);
        expect(
          find.text('Copied file “Daft Punk - Instant Crush.mp3” to clipboard'),
          findsOneWidget,
        );

        // Android: invokes onShareFile with the track's local path.
        await pumpShell(android: true);
        final androidMenuButton = find.byIcon(Icons.more_vert_rounded).first;
        await tester.tap(androidMenuButton);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Share'));
        await tester.pumpAndSettle();
        final androidSystemShare = find.text('Share');
        if (androidSystemShare.evaluate().isNotEmpty) {
          await tester.tap(androidSystemShare.last);
          await tester.pumpAndSettle();
        }
        await tester.pumpAndSettle();
        expect(androidSharedPath, songFile.path);
      } finally {
        debugDefaultTargetPlatformOverride = null;
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await tester.runAsync(local.close);
        unawaited(playback.dispose());
        await tester.pump();
      }
    },
  );

  test(
    'shareTrack bakes edited title, artist, and custom cover into shared copy',
    () async {
      final dir = Directory.systemTemp.createTempSync('sone_share_baked_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final musicDir = Directory('${dir.path}/Music')..createSync();
      // Valid minimal MP3 stream (12 MPEG-1 Layer III 128kbps 44.1kHz frames).
      final mp3Frame = Uint8List(417)
        ..[0] = 0xFF
        ..[1] = 0xFB
        ..[2] = 0x90;
      final mp3Bytes = BytesBuilder();
      for (var i = 0; i < 12; i++) {
        mp3Bytes.add(mp3Frame);
      }
      final songFile = File('${musicDir.path}/raw-track.mp3')
        ..writeAsBytesSync(mp3Bytes.takeBytes());
      final pngCover = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAIAAADZF8uwAAABmklEQVQY0wXBy47SUBgA4P9cei8gKZcOGY3E0Yw6a5fO3qVb'
        'X8A3c+UbmGiMGyeROBoGhIIBpnJpej8tnF79PvQlHV8rmuso+s6XFDy9yMJfdrvXfWZeAuTsYLNWSd6+u5pA1J8wq3B0Xqxu'
        'fopR+ScNGy7jfPYtLImcUf9DEryxt/6oIi/H1voVk6JcTMzF104Na5Mfp1slwO3L5ug2nAvqnkaacY4Fzk+ERAZL1urB1nC'
        'gLypa3Me8WZ+lQzd1vxdW7tGVJlP5UWkJf6umIZKsjUhlPF+6pXSzKT7hze/yozTfm/Fny7IvMrufH8tTP7olL15f4ya2'
        'VjGgE35K4HEtOVupltieNUSn4cw8lNHkNF4STO3zXZSXND3CJPV0Ac06g16ww/Oh8KTw0PuHMCLGSCwUsd/dVH4o5FBImp'
        'SJMTeHQldTzH/0MDB9EZFAj+VAhSsftgCUJcoAMsO+r9oieD3SaZV3P3yuqkoQB8SGRBNhUQLS6+yAmLeMaRQgHT8wqnAF'
        'tQCgQYsBKoDLcIaAH6nWknCYTP8Dyqje6s5/+nMAAAAASUVORK5CYII=',
      );

      final local = LocalLibraryController.openSync(
        databasePath: '${dir.path}/local.sqlite',
        defaultFolders: [
          LocalFolder(path: musicDir.path, label: 'Music', addedAtMs: 0),
        ],
      );
      await local.rescan();
      await local.updateTrackMetadata(
        path: songFile.path,
        title: 'Поделиться Треком',
        artist: 'Сонэ',
        artworkBytes: pngCover,
      );

      final playback = PlaybackController(_FakeAudioEngine());
      late AudioMetadata sharedMeta;
      Uint8List? sharedArtwork;
      bool? passedCleanCopy;
      late String stagedPathSeen;
      final model = ShellController(
        playback: playback,
        localLibrary: local,
        onShareFile: (path, {title, artist, forceCleanCopy = false}) async {
          stagedPathSeen = path;
          passedCleanCopy = forceCleanCopy;
          sharedMeta = await readAudioMetadata(path);
          sharedArtwork = await readAudioArtwork(path);
          return true;
        },
      );
      addTearDown(() async {
        model.dispose();
        await playback.dispose();
        await local.close();
      });

      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      try {
        final outcome = await model.shareTrack(model.allTracks.single);
        expect(outcome.ok, isTrue);
        expect(outcome.copiedText, 'Сонэ - Поделиться Треком.mp3');
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
      expect(passedCleanCopy, isTrue);
      expect(stagedPathSeen, isNot(songFile.path));
      expect(File(stagedPathSeen).existsSync(), isFalse);
      expect(sharedMeta.title, 'Поделиться Треком');
      expect(sharedMeta.artist, 'Сонэ');
      expect(sharedArtwork, pngCover);
      // Original library file stays unedited.
      expect((await readAudioMetadata(songFile.path)).title, 'raw-track');
      expect(await readAudioArtwork(songFile.path), isNull);
    },
  );
}

final class _DelayedSeekAudioEngine extends _FakeAudioEngine {
  Completer<Duration?>? _seekCompleter;
  int _session = 0;

  @override
  Future<AudioProgress?> open(String localPath, int session) async {
    _session = session;
    return AudioProgress(
      session,
      const Duration(seconds: 5),
      const Duration(seconds: 100),
      true,
    );
  }

  void emitPosition(Duration pos) {
    _events.add(
      AudioProgress(_session, pos, const Duration(seconds: 100), true),
    );
  }

  @override
  Future<Duration?> seek(Duration position) {
    final completer = Completer<Duration?>();
    _seekCompleter = completer;
    return completer.future;
  }

  void completeSeek(Duration pos) {
    emitPosition(pos);
    _seekCompleter?.complete(pos);
    _seekCompleter = null;
  }
}

final class _FakeAudioEngine implements AudioEngine {
  final _events = StreamController<AudioEvent>.broadcast();
  final openedPaths = <String>[];
  double volume = 1;
  bool disposed = false;

  @override
  Stream<AudioEvent> get events => _events.stream;

  @override
  Future<AudioProgress?> open(String localPath, int session) async {
    openedPaths.add(localPath);
    return AudioProgress(
      session,
      Duration.zero,
      const Duration(seconds: 120),
      true,
    );
  }

  @override
  Future<void> play() async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> stop() async {}

  @override
  Future<Duration?> seek(Duration position) async => position;

  @override
  Future<void> setVolume(double value) async {
    volume = value;
  }

  @override
  void cancelPending() {}

  @override
  Future<void> dispose() {
    disposed = true;
    return _events.close();
  }
}

final class _StubSession extends MusicSession {
  int startCalls = 0;
  SessionStage _stage = SessionStage.starting;
  AuthPrompt? _prompt;

  @override
  SessionStage get stage => _stage;
  @override
  AuthPrompt? get prompt => _prompt;
  @override
  SessionProblem? get problem => null;
  @override
  int? get errorCode => null;
  @override
  SourceChat? get selectedChat => null;
  @override
  List<Track> get tracks => const [];
  @override
  bool get syncing => false;
  @override
  bool get syncFailed => false;

  @override
  Future<void> start({bool replaceCredentials = false}) async {
    startCalls++;
    _stage = SessionStage.credentials;
    _prompt = const AuthPrompt(input: AuthInput.apiId);
    notifyListeners();
  }

  @override
  void submit(String value) {}

  @override
  void changePhoneNumber() => throw UnimplementedError();

  @override
  Future<void> signOut() => throw UnimplementedError();

  @override
  void resendCode() {}

  @override
  Future<List<SourceChat>> chats(String query) async => const [];

  @override
  Future<void> selectChat(SourceChat chat) async {}

  @override
  Future<void> sync() async {}

  @override
  Future<String> download(Track track) async => throw UnimplementedError();

  @override
  Future<void> close() async => super.dispose();
}
