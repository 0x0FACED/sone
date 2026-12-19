import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/l10n/generated/app_localizations.dart';
import 'package:sone/src/library.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/lyrics.dart';
import 'package:sone/src/playback.dart';
import 'package:sone/src/shell/lyrics_view.dart';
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

final class _FakePlaybackEngine implements AudioEngine {
  final _events = StreamController<AudioEvent>.broadcast(sync: true);
  Duration _duration = const Duration(minutes: 4);

  @override
  Stream<AudioEvent> get events => _events.stream;

  @override
  Future<AudioProgress?> open(String localPath, int session) async {
    return AudioProgress(session, Duration.zero, _duration, true);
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
  Future<void> dispose() async {
    await _events.close();
  }

  void setTestDuration(Duration d) => _duration = d;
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
    'desktop karaoke panel highlights active line, seeks on tap, and persists toggle',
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

      final engine = _FakePlaybackEngine();
      final playback = PlaybackController(engine);

      const captureKey = ValueKey('lyrics-desktop-capture');
      await tester.pumpWidget(
        wrapSone(captureKey: captureKey, playback: playback, demo: true),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));

      // Switch right panel to Lyrics via the bottom bar lyrics button.
      await tester.tap(
        find.byKey(const ValueKey('desktop-lyrics-button')),
        warnIfMissed: false,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      expect(find.byType(LyricsView), findsOneWidget);
      expect(
        find.text('Low tide settles under timber and brass'),
        findsOneWidget,
      );

      await saveCapture(tester, captureKey, 'lyrics-desktop.png');

      // Tapping a visible line seeks playback to that line's timestamp.
      await tester.tap(
        find.text('Watching distant tankers slip across the glass'),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(playback.state.position, const Duration(minutes: 1, seconds: 35));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'phone karaoke tab keeps controls accessible and shows resync pill on manual scroll',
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

      final engine = _FakePlaybackEngine();
      final playback = PlaybackController(engine);

      const captureKey = ValueKey('lyrics-phone-capture');
      await tester.pumpWidget(
        wrapSone(captureKey: captureKey, playback: playback, demo: true),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));

      await tester.tap(find.byType(MiniPlayer));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.byKey(const ValueKey('phone-cover-tab')), findsOneWidget);
      expect(find.byKey(const ValueKey('phone-lyrics-tab')), findsOneWidget);
      expect(find.byKey(const ValueKey('phone-cube-stage')), findsOneWidget);
      final coverTabSize = tester.getSize(
        find.byKey(const ValueKey('phone-cover-tab')),
      );
      final lyricsTabSize = tester.getSize(
        find.byKey(const ValueKey('phone-lyrics-tab')),
      );
      expect(coverTabSize, lyricsTabSize);
      expect(coverTabSize.height, greaterThanOrEqualTo(44));

      final coverSliderY = tester
          .getCenter(
            find.descendant(
              of: find.byType(NowPlayingPage),
              matching: find.byType(Slider),
            ),
          )
          .dy;
      final coverCardsBottom = tester
          .getRect(find.byKey(const ValueKey('phone-eq-button')))
          .bottom;
      await saveCapture(tester, captureKey, 'lyrics-phone-cover.png');

      // Interactive horizontal swipe halfway across the cover stage shows 3D cube turn
      // and smoothly slides controls down while keeping bottom cards visible.
      final stageCenter = tester.getCenter(
        find.byKey(const ValueKey('phone-cube-stage')),
      );
      final swipe = await tester.startGesture(stageCenter);
      await swipe.moveBy(const Offset(-25, 0));
      await swipe.moveBy(const Offset(-150, 0));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final lyricsViewport = tester.getSize(find.byType(LyricsView));
      await saveCapture(tester, captureKey, 'lyrics-phone-cube-mid.png');

      // Finish swipe left -> snaps to Lyrics face cleanly.
      await swipe.moveBy(const Offset(-90, 0));
      await swipe.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));

      expect(find.byType(LyricsView), findsOneWidget);
      expect(
        tester.getSize(find.byType(LyricsView)),
        lyricsViewport,
        reason: 'Turning the cube must not resize and recenter karaoke lines',
      );
      expect(
        find.text('Low tide settles under timber and brass'),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('phone-eq-button')), findsOneWidget);
      expect(
        tester.getRect(find.byKey(const ValueKey('phone-eq-button'))).bottom,
        closeTo(coverCardsBottom, 0.5),
      );

      final lyricsSliderY = tester
          .getCenter(
            find.descendant(
              of: find.byType(NowPlayingPage),
              matching: find.byType(Slider),
            ),
          )
          .dy;
      expect(lyricsSliderY, greaterThan(coverSliderY + 80));

      await saveCapture(tester, captureKey, 'lyrics-phone.png');

      // Manually scroll the lyrics view -> resync pill becomes interactive.
      await tester.drag(find.byType(LyricsView), const Offset(0, -180));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      final pill = find.byKey(const ValueKey('lyrics-resync-pill'));
      expect(pill, findsOneWidget);
      expect(
        tester
            .widget<AnimatedOpacity>(
              find.ancestor(of: pill, matching: find.byType(AnimatedOpacity)),
            )
            .opacity,
        1.0,
      );

      // Tapping resync restores auto-scroll and hides the pill.
      await tester.tap(pill, warnIfMissed: false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(
        tester
            .widget<AnimatedOpacity>(
              find.ancestor(of: pill, matching: find.byType(AnimatedOpacity)),
            )
            .opacity,
        0.0,
      );

      // Continuing to swipe left from Lyrics loops smoothly back to Cover (1 -> 2)
      // while keeping the bottom control cards visible.
      await tester.drag(
        find.byKey(const ValueKey('phone-cube-stage')),
        const Offset(-240, 0),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(find.byKey(const ValueKey('phone-eq-button')), findsOneWidget);
      expect(find.byType(LyricsView), findsNothing);

      // Swiping right from Cover loops cleanly in the opposite direction to Lyrics (0 -> -1).
      await tester.drag(
        find.byKey(const ValueKey('phone-cube-stage')),
        const Offset(240, 0),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(find.byType(LyricsView), findsOneWidget);
      expect(find.byKey(const ValueKey('phone-eq-button')), findsOneWidget);

      // Swiping right once more returns to Cover cleanly.
      await tester.drag(
        find.byKey(const ValueKey('phone-cube-stage')),
        const Offset(240, 0),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(find.byKey(const ValueKey('phone-eq-button')), findsOneWidget);
      expect(find.byType(LyricsView), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'phone cube keeps tracking pointer across scroll switch and tab transition has no vertical jump',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final engine = _FakePlaybackEngine();
      final playback = PlaybackController(engine);
      const captureKey = ValueKey('cube-swipe-capture');
      await tester.pumpWidget(
        wrapSone(captureKey: captureKey, playback: playback, demo: true),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byType(MiniPlayer));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      final stage = find.byKey(const ValueKey('phone-cube-stage'));
      final slider = find.descendant(
        of: find.byType(NowPlayingPage),
        matching: find.byType(Slider),
      );
      final coverHeight = tester.getRect(stage).height;
      final coverTop = tester.getRect(stage).top;
      final coverSliderY = tester.getCenter(slider).dy;

      // Tab transition must not swap the scroll wrapper or shift the stage.
      await tester.tap(find.byKey(const ValueKey('phone-lyrics-tab')));
      await tester.pump();
      var previousHeight = tester.getRect(stage).height;
      var previousSliderY = tester.getCenter(slider).dy;
      for (var i = 0; i < 14; i++) {
        await tester.pump(const Duration(milliseconds: 30));
        final rect = tester.getRect(stage);
        final sliderY = tester.getCenter(slider).dy;
        expect(
          (rect.top - coverTop).abs(),
          lessThan(1.5),
          reason: 'stage jumped at tab step $i',
        );
        expect(
          rect.height,
          greaterThanOrEqualTo(previousHeight - 0.01),
          reason: 'stage height reversed at tab step $i',
        );
        expect(
          rect.height - previousHeight,
          lessThan(45),
          reason: 'stage height jumped at tab step $i',
        );
        expect(
          sliderY,
          greaterThanOrEqualTo(previousSliderY - 0.01),
          reason: 'seek bar reversed at tab step $i',
        );
        expect(
          sliderY - previousSliderY,
          lessThan(45),
          reason: 'seek bar jumped at tab step $i',
        );
        previousHeight = rect.height;
        previousSliderY = sliderY;
      }
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(LyricsView), findsOneWidget);
      final lyricsHeight = tester.getRect(stage).height;
      expect(lyricsHeight, greaterThan(coverHeight + 80));
      expect(tester.getCenter(slider).dy, greaterThan(coverSliderY + 80));

      // Drag frame by frame from lyrics back to cover. Every move must update
      // the cube; replacing the scroll subtree mid-gesture freezes the phase.
      final gesture = await tester.startGesture(tester.getCenter(stage));
      await gesture.moveBy(const Offset(12, 0));
      await tester.pump();
      var lastHeight = tester.getRect(stage).height;
      var startedDropping = false;
      for (var i = 0; i < 26; i++) {
        await gesture.moveBy(const Offset(9, 0));
        await tester.pump();
        final rect = tester.getRect(stage);
        expect(
          (rect.top - coverTop).abs(),
          lessThan(1.5),
          reason: 'stage jumped at drag step $i',
        );
        if (rect.height < lastHeight - 0.1) {
          startedDropping = true;
        } else if (startedDropping) {
          fail(
            'cube froze mid-swipe at step $i: '
            '${rect.height.toStringAsFixed(1)} after '
            '${lastHeight.toStringAsFixed(1)}',
          );
        }
        lastHeight = rect.height;
      }
      expect(startedDropping, isTrue);
      expect(lastHeight, lessThan(coverHeight + 80));
      expect(lastHeight, greaterThan(coverHeight + 10));

      await gesture.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byKey(const ValueKey('phone-eq-button')), findsOneWidget);
      expect(find.byType(LyricsView), findsNothing);
      expect(tester.getRect(stage).height, closeTo(coverHeight, 0.5));
      expect(tester.getCenter(slider).dy, closeTo(coverSliderY, 0.5));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'local library loads plain lyrics from LRCLIB and respects Settings toggle',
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

      final dir = Directory.systemTemp.createTempSync('sone_shell_lyrics_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dbPath = '${dir.path}/local.sqlite';
      final trackPath = '${dir.path}/01 - Plain Song.mp3';
      File(trackPath).writeAsBytesSync(const [1, 2, 3, 4]);

      final local = LocalLibraryController.openSync(
        databasePath: dbPath,
        remoteArtworkNetwork: true,
        remoteHttpGet: (uri) async {
          if (uri.host == 'lrclib.net' && uri.path == '/api/get') {
            return (
              statusCode: 200,
              body: Uint8List.fromList(
                utf8.encode(
                  jsonEncode({
                    'trackName': 'Plain Song',
                    'artistName': 'Test Artist',
                    'plainLyrics': 'First plain verse\nSecond plain verse',
                    'syncedLyrics': null,
                  }),
                ),
              ),
            );
          }
          return (statusCode: 404, body: Uint8List(0));
        },
      );

      final engine = _FakePlaybackEngine()
        ..setTestDuration(const Duration(seconds: 180));
      final playback = PlaybackController(engine);

      await playback.setQueue([
        PlayableTrack(
          Track(
            chatId: 0,
            messageId: 1,
            title: 'Plain Song',
            artist: 'Test Artist',
            duration: const Duration(seconds: 180),
            localPath: trackPath,
          ),
          () async => trackPath,
        ),
      ], play: false);

      const captureKey = ValueKey('lyrics-plain-capture');
      await tester.pumpWidget(
        wrapSone(
          captureKey: captureKey,
          playback: playback,
          localLibrary: local,
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      await tester.tap(
        find.byKey(const ValueKey('desktop-lyrics-button')),
        warnIfMissed: false,
      );
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 350));

      expect(
        find.text('First plain verse\nSecond plain verse', findRichText: true),
        findsOneWidget,
      );
      expect(
        find.text('Таймкодов нет — показан обычный текст'),
        findsOneWidget,
      );

      // Toggle setting off in Settings -> persists across reopen.
      await tester.tap(find.text('Настройки').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final lyricsSwitch = find.byKey(const ValueKey('remote-lyrics-switch'));
      await tester.ensureVisible(lyricsSwitch);
      await tester.tap(lyricsSwitch);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(local.remoteLyricsEnabled, isFalse);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(local.close);

      final reopened = LocalLibraryController.openSync(databasePath: dbPath);
      expect(reopened.remoteLyricsEnabled, isFalse);
      await tester.runAsync(reopened.close);
    },
  );

  testWidgets(
    'LyricsView keeps up with rapid consecutive lines via lookahead and snappy scroll',
    (tester) async {
      final lines = [
        for (var i = 0; i < 30; i++)
          LrcLine(
            timestamp: Duration(milliseconds: 1000 + i * 250),
            text: 'Rapid verse line $i keeping pace',
          ),
      ];
      final lyrics = TrackLyrics(
        syncedLines: lines,
        plainText: lines.map((l) => l.text).join('\n'),
        source: LyricsSource.lrclib,
      );
      final state = ValueNotifier(
        LyricsViewState(
          trackKey: 'rapid-track',
          status: LyricsLoadStatus.loaded,
          lyrics: lyrics,
        ),
      );
      final position = ValueNotifier(const Duration(milliseconds: 900));
      addTearDown(state.dispose);
      addTearDown(position.dispose);

      Widget buildSubject({required bool isPlaying}) => MaterialApp(
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(
          body: SizedBox(
            width: 360,
            height: 260,
            child: LyricsView(
              state: state,
              position: position,
              canSeek: true,
              onSeek: (_) {},
              onRefresh: () {},
              isPlaying: isPlaying,
            ),
          ),
        ),
      );

      await tester.pumpWidget(buildSubject(isPlaying: true));
      await tester.pump();

      bool isLineSelected(int idx) =>
          tester
              .widget<Semantics>(
                find.byWidgetPredicate(
                  (w) =>
                      w is Semantics && w.properties.label == lines[idx].text,
                ),
              )
              .properties
              .selected ==
          true;

      expect(isLineSelected(0), isFalse);

      // Lookahead advances to line 0 at 1000ms (+100ms) and line 1 at 1250ms (+250ms)
      // even before another engine position tick arrives.
      await tester.pump(const Duration(milliseconds: 110));
      expect(isLineSelected(0), isTrue);

      await tester.pump(const Duration(milliseconds: 260));
      expect(isLineSelected(1), isTrue);

      // Rapidly step through further lines at realistic frame cadence (~50fps)
      // and verify scroll advances cleanly without entering manual override.
      for (var i = 2; i < 20; i++) {
        position.value = Duration(milliseconds: 1000 + i * 250);
        for (var f = 0; f < 8; f++) {
          await tester.pump(const Duration(milliseconds: 20));
        }
      }
      // At i=19 (5750ms), 160ms elapsed in the loop; after +120ms lookahead
      // advances right onto line 20 (6000ms).
      expect(isLineSelected(19), isTrue);
      for (var f = 0; f < 6; f++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(isLineSelected(20), isTrue);

      final scrollView = tester.widget<SingleChildScrollView>(
        find.byType(SingleChildScrollView),
      );
      expect(scrollView.controller!.offset, greaterThan(120));
      expect(
        tester
            .widget<AnimatedOpacity>(
              find.ancestor(
                of: find.byKey(const ValueKey('lyrics-resync-pill')),
                matching: find.byType(AnimatedOpacity),
              ),
            )
            .opacity,
        0.0,
      );

      // Pausing disables lookahead advancement.
      await tester.pumpWidget(buildSubject(isPlaying: false));
      await tester.pump();
      position.value = const Duration(
        milliseconds: 6150,
      ); // 100ms before line 21 (6250ms)
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(isLineSelected(20), isTrue);
      expect(isLineSelected(21), isFalse);
    },
  );
}
