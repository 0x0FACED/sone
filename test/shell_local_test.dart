import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/l10n/generated/app_localizations.dart';
import 'package:sone/src/library.dart';
import 'package:sone/src/local/audio_metadata.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/playback.dart';
import 'package:sone/src/session/session.dart';
import 'package:sone/src/shell/components.dart';
import 'package:sone/src/shell/duplicates_sheet.dart';
import 'package:sone/src/shell/model.dart';
import 'package:sone/src/shell/player_view.dart';
import 'package:sone/src/shell/playlist_view.dart';
import 'package:sone/src/shell/search_view.dart';
import 'package:sone/src/shell/workspace.dart';

void main() {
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
      expect(find.text('Connect Telegram'), findsOneWidget);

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

      // Clicking "Connect Telegram" starts the optional Telegram flow in a dialog.
      await tester.tap(find.text('Connect Telegram'));
      await tester.pumpAndSettle();
      expect(session.startCalls, 1);
      expect(find.text('Telegram API ID'), findsOneWidget);

      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();

      // Sidebar Settings item opens basic settings including language switching.
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      expect(find.text('Local folders'), findsOneWidget);
      expect(find.text('Playback'), findsNothing);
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
      expect(find.text('1.0.0'), findsOneWidget);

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
      final remove = find.byKey(const ValueKey('remove-local-tracks'));

      await tester.longPress(first, kind: kind);
      await tester.pumpAndSettle();
      expect(actions, findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(actions, findsNothing);
      expect(first, findsOneWidget);

      await tester.longPress(first, kind: kind);
      await tester.pumpAndSettle();
      await tester.tap(second, kind: kind);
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

      // Bottom navigation shows Library, Favorites, Search and Settings (not Recent/Collections),
      // and header places icon-only Add folder & Rescan controls inline with Sone.
      expect(find.text('Settings'), findsOneWidget);
      expect(find.text('Search'), findsOneWidget);
      expect(find.text('Recent'), findsNothing);
      expect(find.text('Collections'), findsNothing);
      expect(find.byTooltip('About'), findsNothing);
      expect(find.text('Add folder'), findsNothing);

      final soneCenterY = tester.getCenter(find.text('Sone')).dy;
      final addFolderBtn = find.byTooltip('Add folder');
      final rescanBtn = find.byTooltip('Rescan local folders');
      expect(addFolderBtn, findsOneWidget);
      expect(rescanBtn, findsOneWidget);
      expect(
        (tester.getCenter(addFolderBtn).dy - soneCenterY).abs(),
        lessThan(8),
      );
      expect((tester.getCenter(rescanBtn).dy - soneCenterY).abs(), lessThan(8));

      // Scrolling down floats the search field while keeping header controls inline.
      expect(
        find.byWidgetPredicate(
          (widget) => widget is SoneSearchField && widget.floating,
        ),
        findsNothing,
      );
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -420));
      await tester.pumpAndSettle();
      expect(addFolderBtn, findsOneWidget);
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
      await tester.tap(find.text('Queue'));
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

      // Tapping Settings in bottom navigation shows artwork toggle and About section,
      // and hides the removed Playback section.
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      expect(find.text('Playback'), findsNothing);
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
      expect(find.text('1.0.0'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.runAsync(() => localLibrary.close());
    },
  );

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
      await tester.tap(find.text('Playlists'));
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
  Future<void> setVolume(double volume) async {}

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
  AuthInput? _input;

  @override
  SessionStage get stage => _stage;
  @override
  AuthInput? get input => _input;
  @override
  bool get rejected => false;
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
    _input = AuthInput.apiId;
    notifyListeners();
  }

  @override
  void submit(String value) {}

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
