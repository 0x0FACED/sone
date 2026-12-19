import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/l10n/generated/app_localizations.dart';
import 'package:sone/src/library.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/playback.dart';
import 'package:sone/src/shell/artwork.dart';
import 'package:sone/src/shell/demo_audio.dart';
import 'package:sone/src/shell/components.dart';
import 'package:sone/src/shell/design.dart';
import 'package:sone/src/shell/model.dart';
import 'package:sone/src/shell/player_view.dart';
import 'package:sone/src/shell/workspace.dart';

void main() {
  for (final fullPlayer in [false, true]) {
    final surface = fullPlayer ? 'Full player' : 'Mini player';

    testWidgets('$surface retains artist and announces loading and failure', (
      tester,
    ) async {
      _usePhoneSize(tester);
      final semantics = tester.ensureSemantics();
      final playback = PlaybackController(DemoAudioEngine());
      final model = ShellController(playback: playback);
      await tester.pumpWidget(_app(_player(model, fullPlayer: fullPlayer)));

      final pendingPath = Completer<String>();
      unawaited(
        playback
            .setQueue([
              PlayableTrack(_track('Sone Artist'), () => pendingPath.future),
            ])
            .onError<PlaybackException>((_, _) {}),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('Sone Artist'), findsOneWidget);
      expect(find.text('Preparing audio…'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.bySemanticsLabel('Preparing audio…'), findsOneWidget);

      pendingPath.completeError(StateError('Audio file unavailable'));
      await tester.pumpAndSettle();

      expect(find.text('Could not play this track.'), findsOneWidget);
      expect(
        find.bySemanticsLabel('Could not play this track.'),
        findsOneWidget,
      );
      expect(find.byTooltip('Try again'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.bySemanticsLabel('Preparing audio…'), findsNothing);

      semantics.dispose();
      await tester.pumpWidget(const SizedBox.shrink());
      model.dispose();
      unawaited(playback.dispose());
      await tester.pump();
    });

    testWidgets(
      '$surface scrolls overflowing artist unless motion is reduced',
      (tester) async {
        _usePhoneSize(tester);
        const artistName = 'An Artist Name That Is Too Long for the Player';
        final reduceMotion = ValueNotifier(false);
        addTearDown(reduceMotion.dispose);
        final playback = PlaybackController(DemoAudioEngine());
        unawaited(
          playback.setQueue([
            PlayableTrack(
              _track(artistName),
              () async => DemoAudioEngine.pathFor(const Duration(minutes: 2)),
            ),
          ], play: false),
        );
        await tester.pump();
        final model = ShellController(playback: playback);
        await tester.pumpWidget(
          _app(
            _player(model, fullPlayer: fullPlayer),
            reduceMotion: reduceMotion,
          ),
        );

        final artist = find.text(artistName);
        final start = tester.getTopLeft(artist).dx;
        await tester.pump(const Duration(milliseconds: 2200));
        await tester.pump(const Duration(milliseconds: 500));
        expect(tester.getTopLeft(artist).dx, lessThan(start));

        // The label holds at the end until the fade has completed.
        await tester.pump(const Duration(seconds: 17));
        await tester.pump();
        final end = tester.getTopLeft(artist).dx;
        expect(end, lessThan(start));
        await tester.pump(const Duration(milliseconds: 1200));
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.getTopLeft(artist).dx, closeTo(end, 0.1));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();
        expect(tester.getTopLeft(artist).dx, closeTo(start, 0.1));

        reduceMotion.value = true;
        await tester.pump();
        final reducedStart = tester.getTopLeft(artist).dx;
        await tester.pump(const Duration(seconds: 4));
        expect(tester.widget<Text>(artist).overflow, TextOverflow.ellipsis);
        expect(tester.getTopLeft(artist).dx, closeTo(reducedStart, 0.1));

        await tester.pumpWidget(const SizedBox.shrink());
        model.dispose();
        unawaited(playback.dispose());
        await tester.pump();
      },
    );
  }

  testWidgets('Only opted-in covers crossfade inside the existing clip', (
    tester,
  ) async {
    final artwork = ValueNotifier(1);
    final reduceMotion = ValueNotifier(false);
    addTearDown(artwork.dispose);
    addTearDown(reduceMotion.dispose);
    const playerKey = ValueKey('player-cover');
    const rowKey = ValueKey('row-cover');
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: ValueListenableBuilder<int>(
            valueListenable: artwork,
            builder: (context, value, child) => Row(
              children: [
                TrackArtwork(
                  key: playerKey,
                  artwork: value,
                  size: 42,
                  crossfade: true,
                ),
                TrackArtwork(key: rowKey, artwork: value, size: 42),
              ],
            ),
          ),
        ),
        reduceMotion: reduceMotion,
      ),
    );

    final playerClip = find.descendant(
      of: find.byKey(playerKey),
      matching: find.byType(ClipRRect),
    );
    final playerLayers = find.descendant(
      of: playerClip,
      matching: find.byType(CustomPaint),
    );
    final rowLayers = find.descendant(
      of: find.byKey(rowKey),
      matching: find.byType(CustomPaint),
    );
    expect(playerLayers, findsOneWidget);

    artwork.value = 2;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 90));
    expect(playerLayers, findsNWidgets(2));
    expect(rowLayers, findsOneWidget);
    expect(tester.getSize(playerClip), const Size.square(42));

    await tester.pumpAndSettle();
    expect(playerLayers, findsOneWidget);
    reduceMotion.value = true;
    artwork.value = 3;
    await tester.pump();
    expect(playerLayers, findsOneWidget);
    expect(tester.getSize(playerClip), const Size.square(42));
  });

  testWidgets(
    'Mini player follows downward drag and cancels without stopping',
    (tester) async {
      _usePhoneSize(tester);
      final playback = PlaybackController(DemoAudioEngine());
      await playback.setQueue([
        PlayableTrack(
          _track('Sone Artist'),
          () async => DemoAudioEngine.pathFor(const Duration(minutes: 2)),
        ),
      ]);
      final model = ShellController(playback: playback);
      final reduceMotion = ValueNotifier(false);
      addTearDown(reduceMotion.dispose);
      var opens = 0;
      await tester.pumpWidget(
        _app(
          _player(model, fullPlayer: false, onOpen: () => opens++),
          reduceMotion: reduceMotion,
        ),
      );
      final card = find.byType(SoneTapCard);
      final origin = tester.getTopLeft(card);
      final gesture = await tester.startGesture(
        tester.getCenter(find.text('Sone Artist')),
      );
      await gesture.moveBy(const Offset(0, 24));
      await tester.pump();
      final dragStart = tester.getTopLeft(card);
      await gesture.moveBy(const Offset(0, 30));
      await tester.pump();
      expect(tester.getTopLeft(card).dy, closeTo(dragStart.dy + 30, 0.1));
      expect(playback.state.status, PlaybackStatus.playing);
      expect(opens, 0);

      await gesture.cancel();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(tester.getTopLeft(card).dy, greaterThan(origin.dy));
      expect(tester.getTopLeft(card).dy, lessThan(dragStart.dy + 30));
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.getTopLeft(card).dy, closeTo(origin.dy, 0.1));
      expect(model.miniPlayerVisible, isTrue);
      expect(playback.state.status, PlaybackStatus.playing);

      await tester.drag(find.text('Sone Artist'), const Offset(0, -160));
      await tester.pump();
      expect(tester.getTopLeft(card).dy, closeTo(origin.dy, 0.1));
      expect(model.miniPlayerVisible, isTrue);
      await tester.tap(find.text('Sone Artist'));
      expect(opens, 1);
      await tester.tap(find.byTooltip('Pause'));
      await tester.pump();
      expect(playback.state.status, PlaybackStatus.paused);
      await tester.drag(find.byType(Slider), const Offset(50, 0));
      await tester.pump();
      expect(tester.getTopLeft(card).dy, closeTo(origin.dy, 0.1));
      expect(model.miniPlayerVisible, isTrue);
      expect(playback.state.position, greaterThan(Duration.zero));

      reduceMotion.value = true;
      await tester.pump();
      final reducedGesture = await tester.startGesture(
        tester.getCenter(find.text('Sone Artist')),
      );
      await reducedGesture.moveBy(const Offset(0, 24));
      await reducedGesture.moveBy(const Offset(0, 20));
      await tester.pump();
      expect(tester.getTopLeft(card).dy, greaterThan(origin.dy));
      await reducedGesture.cancel();
      await tester.pump();
      expect(tester.getTopLeft(card).dy, closeTo(origin.dy, 0.1));
      await tester.fling(find.text('Sone Artist'), const Offset(0, 100), 1200);
      await tester.pump();
      expect(model.miniPlayerVisible, isFalse);
      expect(playback.state.status, PlaybackStatus.stopped);
      expect(opens, 1);

      await tester.pumpWidget(const SizedBox.shrink());
      model.dispose();
      unawaited(playback.dispose());
      await tester.pump();
    },
  );

  testWidgets('Mini dismissal stops but retains queue and external controls', (
    tester,
  ) async {
    _usePhoneSize(tester);
    final playback = PlaybackController(DemoAudioEngine());
    final first = _track('Sone Artist');
    final second = Track(
      chatId: 1,
      messageId: 3,
      title: 'Next track',
      artist: 'Next artist',
      duration: const Duration(minutes: 2),
    );
    PlayableTrack entry(Track track) => PlayableTrack(
      track,
      () async => DemoAudioEngine.pathFor(track.duration),
    );
    await playback.setQueue([entry(first), entry(second)]);
    final model = ShellController(playback: playback);
    await tester.pumpWidget(_app(_player(model, fullPlayer: false)));
    await tester.tap(find.byTooltip('Next track'));
    await tester.pump();
    expect(playback.state.track, same(second));
    await playback.previous();
    await tester.pump();
    await playback.seek(const Duration(seconds: 20));
    await tester.drag(find.text('Sone Artist'), const Offset(0, 160));
    await tester.pump();
    expect(playback.state.status, PlaybackStatus.stopped);
    expect(playback.state.position, Duration.zero);
    expect(playback.state.track, same(first));
    expect(playback.state.upcoming.single, same(second));
    expect(model.miniPlayerVisible, isFalse);
    expect(find.byType(MiniPlayer), findsNothing);

    // Later stopped/transport preference snapshots must not revive the card.
    await playback.stop();
    await playback.setVolume(0.7);
    playback.refreshTrackMetadata(_track('Edited Artist'));
    model.cycleRepeat();
    await tester.pump();
    expect(model.miniPlayerVisible, isFalse);
    expect(model.current?.artist, 'Edited Artist');
    await playback.play();
    await tester.pump();
    expect(model.miniPlayerVisible, isTrue);
    expect(find.byType(MiniPlayer), findsOneWidget);
    model.dismissMiniPlayer();
    await tester.pump();
    await playback.next();
    await tester.pump();
    expect(playback.state.track, same(second));
    expect(playback.state.status, PlaybackStatus.stopped);
    expect(model.miniPlayerVisible, isTrue);

    await tester.pumpWidget(const SizedBox.shrink());
    model.dispose();
    unawaited(playback.dispose());
    await tester.pump();
  });

  testWidgets(
    'Mini swipe belongs to the card rather than its enclosing sheet',
    (tester) async {
      _usePhoneSize(tester);
      final playback = PlaybackController(DemoAudioEngine());
      await playback.setQueue([
        PlayableTrack(
          _track('Sone Artist'),
          () async => DemoAudioEngine.pathFor(const Duration(minutes: 2)),
        ),
      ]);
      final model = ShellController(playback: playback);
      final scroll = ScrollController();
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => TextButton(
              onPressed: () => openSoneSheetRoute<void>(
                context,
                (_) => ListenableBuilder(
                  listenable: model,
                  builder: (context, _) => SoneSwipeDismissSheet(
                    scrollController: scroll,
                    overlay: model.miniPlayerVisible
                        ? Positioned(
                            bottom: 8,
                            left: 12,
                            right: 12,
                            child: MiniPlayer(model: model, onOpen: () {}),
                          )
                        : null,
                    child: ListView(
                      controller: scroll,
                      children: const [Text('Sheet content')],
                    ),
                  ),
                ),
              ),
              child: const Text('Open sheet'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open sheet'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.drag(find.text('Sone Artist'), const Offset(0, 160));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(SoneSwipeDismissSheet), findsOneWidget);
      expect(find.text('Sheet content'), findsOneWidget);
      expect(find.byType(MiniPlayer), findsNothing);
      expect(playback.state.status, PlaybackStatus.stopped);
      await tester.pumpWidget(const SizedBox.shrink());
      scroll.dispose();
      model.dispose();
      unawaited(playback.dispose());
      await tester.pump();
    },
  );

  testWidgets('Dragging the mini player cannot paint into the system inset', (
    tester,
  ) async {
    _usePhoneSize(tester);
    tester.view.viewPadding = const FakeViewPadding(bottom: 24);
    tester.view.padding = const FakeViewPadding(bottom: 24);
    addTearDown(tester.view.resetViewPadding);
    addTearDown(tester.view.resetPadding);
    final playback = PlaybackController(DemoAudioEngine());
    final capture = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: capture,
        child: SoneApp(
          playback: playback,
          demo: true,
          ambientMode: AmbientBackdropMode.off,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final mini = find.byType(MiniPlayer);
    final card = find.descendant(of: mini, matching: find.byType(SoneTapCard));
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(capture),
    );
    Future<List<int>> insetPixels() async => (await tester.runAsync(() async {
      final image = await boundary.toImage();
      try {
        final rgba = (await image.toByteData())!;
        return [
          for (var y = 776; y < 800; y++)
            for (var x = 70; x < 280; x++)
              rgba.getUint32((y * image.width + x) * 4),
        ];
      } finally {
        image.dispose();
      }
    }))!;

    final before = await insetPixels();
    final start = tester.getTopLeft(card);
    final gesture = await tester.startGesture(start + const Offset(56, 20));
    await gesture.moveBy(const Offset(0, 24));
    await gesture.moveBy(const Offset(0, 105));
    await tester.pump();
    expect(tester.getRect(card).bottom, greaterThan(790));
    expect(await insetPixels(), orderedEquals(before));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(mini, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    unawaited(playback.dispose());
    await tester.pump();
  });

  for (final reduced in [false, true]) {
    testWidgets(
      'Phone keyboard preserves dock safe zone and playback (reduced: $reduced)',
      (tester) async {
        _usePhoneSize(tester);
        tester.view.viewPadding = const FakeViewPadding(bottom: 24);
        tester.view.padding = const FakeViewPadding(bottom: 24);
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            FakeAccessibilityFeatures(disableAnimations: reduced);
        addTearDown(tester.view.resetViewPadding);
        addTearDown(tester.view.resetPadding);
        addTearDown(tester.view.resetViewInsets);
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        final playback = PlaybackController(DemoAudioEngine());
        await tester.pumpWidget(SoneApp(playback: playback, demo: true));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await playback.play();
        await tester.pump();
        final mini = find.byType(MiniPlayer);
        final model = tester.widget<MiniPlayer>(mini).model;
        final selected = playback.state.track;
        final upcoming = playback.state.upcoming;
        final navigation = find.byKey(const ValueKey('phone-navigation'));
        final viewport = find.byKey(const ValueKey('phone-library-viewport'));
        final navRect = tester.getRect(navigation);
        final miniRect = tester.getRect(mini);
        final libraryRect = tester.getRect(viewport);
        final searchRect = tester.getRect(find.byType(TextField).first);
        final editableRect = tester.getRect(find.byType(EditableText).first);
        await tester.tap(find.byType(TextField).first);
        await tester.pump();
        expect(tester.getRect(find.byType(TextField).first), searchRect);
        expect(tester.getRect(find.byType(EditableText).first), editableRect);
        expect(navRect.bottom, 776);
        final opacity = find
            .descendant(of: mini, matching: find.byType(FadeTransition))
            .first;

        tester.view.viewInsets = const FakeViewPadding(bottom: 300);
        tester.view.padding = FakeViewPadding.zero;
        await tester.pump();
        if (reduced) {
          expect(tester.getRect(viewport).bottom, 500);
          expect(tester.widget<FadeTransition>(opacity).opacity.value, 0);
        }
        if (!reduced) {
          expect(tester.getRect(viewport), libraryRect);
          await tester.pump(const Duration(milliseconds: 60));
          expect(tester.getRect(viewport).bottom, lessThan(libraryRect.bottom));
          expect(tester.getRect(viewport).bottom, greaterThan(500));
          expect(
            tester.widget<FadeTransition>(opacity).opacity.value,
            inExclusiveRange(0, 1),
          );
        }
        await tester.pump(const Duration(milliseconds: 240));
        expect(tester.getRect(navigation), navRect);
        expect(tester.getRect(mini), miniRect);
        expect(tester.getRect(viewport).top, libraryRect.top);
        expect(tester.getRect(viewport).bottom, 500);
        expect(tester.getRect(find.byType(TextField).first), searchRect);
        expect(tester.getRect(find.byType(EditableText).first), editableRect);
        expect(tester.widget<FadeTransition>(opacity).opacity.value, 0);
        expect(model.miniPlayerVisible, isTrue);
        expect(playback.state.status, PlaybackStatus.playing);
        expect(playback.state.track, same(selected));
        expect(playback.state.upcoming, same(upcoming));
        await tester.enterText(find.byType(TextField).first, 'Night');
        await tester.pump();
        expect(model.query, 'Night');

        // Focus alone must not keep the player hidden with a hardware keyboard.
        tester.view.viewInsets = FakeViewPadding.zero;
        tester.view.padding = const FakeViewPadding(bottom: 24);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 240));
        expect(tester.widget<FadeTransition>(opacity).opacity.value, 1);
        expect(tester.getRect(navigation), navRect);
        expect(tester.getRect(mini), miniRect);
        expect(tester.getRect(viewport), libraryRect);
        expect(playback.state.status, PlaybackStatus.playing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  }

  testWidgets(
    'SoneSheetKeyboardPadding smooths insets without rebuilding child',
    (tester) async {
      _usePhoneSize(tester);
      tester.view.viewPadding = const FakeViewPadding(bottom: 24);
      tester.view.padding = const FakeViewPadding(bottom: 24);
      addTearDown(tester.view.resetViewPadding);
      addTearDown(tester.view.resetPadding);
      addTearDown(tester.view.resetViewInsets);

      var childBuilds = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            resizeToAvoidBottomInset: false,
            body: Align(
              alignment: Alignment.bottomCenter,
              child: SoneSheetKeyboardPadding(
                child: Builder(
                  builder: (context) {
                    childBuilds++;
                    expect(MediaQuery.viewInsetsOf(context).bottom, 0);
                    return const SizedBox(
                      key: ValueKey('sheet-body'),
                      height: 120,
                      width: double.infinity,
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      );

      final body = find.byKey(const ValueKey('sheet-body'));
      // Closed: clears bottom gesture bar (24) + closedSafeAreaGap (12) = 36.
      expect(tester.getRect(body).bottom, 800 - 36);
      expect(childBuilds, 1);

      // Keyboard opens in steps; child must not rebuild and motion must ease.
      tester.view.viewInsets = const FakeViewPadding(bottom: 276);
      tester.view.padding = FakeViewPadding.zero;
      await tester.pump();
      expect(childBuilds, 1);
      expect(tester.getRect(body).bottom, 800 - 36);

      await tester.pump(const Duration(milliseconds: 50));
      final midBottom = tester.getRect(body).bottom;
      expect(midBottom, lessThan(800 - 36));
      expect(midBottom, greaterThan(800 - (276 + SoneSpace.lg)));

      // Late edge-to-edge jump at the end settles smoothly instead of snapping.
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pump();
      expect(tester.getRect(body).bottom, lessThanOrEqualTo(midBottom));
      expect(
        tester.getRect(body).bottom,
        greaterThan(800 - (300 + SoneSpace.lg)),
      );

      await tester.pump(const Duration(milliseconds: 140));
      expect(tester.getRect(body).bottom, 800 - (300 + SoneSpace.lg));
      expect(childBuilds, 1);
    },
  );

  testWidgets('Modal route keeps background phone workspace stable on IME', (
    tester,
  ) async {
    _usePhoneSize(tester);
    tester.view.viewPadding = const FakeViewPadding(bottom: 24);
    tester.view.padding = const FakeViewPadding(bottom: 24);
    addTearDown(tester.view.resetViewPadding);
    addTearDown(tester.view.resetPadding);
    addTearDown(tester.view.resetViewInsets);

    final playback = PlaybackController(DemoAudioEngine());
    await tester.pumpWidget(SoneApp(playback: playback, demo: true));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    final viewport = find.byKey(const ValueKey('phone-library-viewport'));
    final navigation = find.byKey(const ValueKey('phone-navigation'));
    final initialViewport = tester.getRect(viewport);
    final navOpacity = find
        .descendant(of: navigation, matching: find.byType(AnimatedOpacity))
        .first;

    final BuildContext rootContext = tester.element(viewport);
    unawaited(
      showModalBottomSheet<void>(
        context: rootContext,
        isScrollControlled: true,
        builder: (_) => const SoneSheetKeyboardPadding(
          child: SizedBox(height: 140, width: double.infinity),
        ),
      ),
    );
    await tester.pumpAndSettle();

    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    tester.view.padding = FakeViewPadding.zero;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 240));

    expect(tester.getRect(viewport), initialViewport);
    expect(tester.widget<AnimatedOpacity>(navOpacity).opacity, 1);

    await tester.pumpWidget(const SizedBox.shrink());
    unawaited(playback.dispose());
    await tester.pump();
  });

  testWidgets('SoneAmbientBackdrop renders only when active and track has art', (
    tester,
  ) async {
    _usePhoneSize(tester);

    for (final mode in AmbientBackdropMode.values) {
      final playback = PlaybackController(DemoAudioEngine());
      await tester.pumpWidget(
        SoneApp(demo: true, playback: playback, ambientMode: mode),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      final backdrop = find.byType(SoneAmbientBackdrop);
      if (mode == AmbientBackdropMode.off) {
        expect(backdrop, findsNothing);
      } else {
        expect(backdrop, findsWidgets);
        // Active demo track (Low Tide) has artwork -> pre-baked RawImage is present.
        expect(
          find.descendant(of: backdrop.first, matching: find.byType(RawImage)),
          findsOneWidget,
        );
      }

      await tester.pumpWidget(const SizedBox.shrink());
      unawaited(playback.dispose());
      await tester.pump();
    }
  });

  testWidgets(
    'SoneAmbientBackdrop crossfades directly between covers without dipping to dark background',
    (tester) async {
      _usePhoneSize(tester);

      Widget buildBackdrop(int? artwork) => MaterialApp(
        home: SizedBox.expand(
          child: SoneAmbientBackdrop(
            placement: AmbientBackdropPlacement.mainScreen,
            demo: true,
            artwork: artwork,
            title: 'Track $artwork',
          ),
        ),
      );

      await tester.pumpWidget(buildBackdrop(0));
      await tester.pump();
      List<FadeTransition> fades() => tester
          .widgetList<FadeTransition>(
            find.descendant(
              of: find.byType(SoneAmbientBackdrop),
              matching: find.byType(FadeTransition),
            ),
          )
          .toList();
      expect(fades().length, 1);
      expect(fades().single.opacity.value, 1.0);
      expect(find.byKey(const ValueKey('demo:0:mainScreen')), findsOneWidget);

      // Switching to cover 2 crossfades both layers simultaneously (combined
      // weight stays ~1.0 so it never dips to the bare dark background).
      await tester.pumpWidget(buildBackdrop(2));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 180));
      expect(find.byKey(const ValueKey('demo:0:mainScreen')), findsOneWidget);
      expect(find.byKey(const ValueKey('demo:2:mainScreen')), findsOneWidget);
      final midFades = fades();
      expect(midFades.length, 2);
      expect(midFades[0].opacity.value, inExclusiveRange(0.0, 1.0));
      expect(midFades[1].opacity.value, inExclusiveRange(0.0, 1.0));
      expect(
        midFades[0].opacity.value + midFades[1].opacity.value,
        closeTo(1.0, 0.001),
      );

      // Once crossfade completes (360ms), outgoing layer is removed cleanly.
      await tester.pump(const Duration(milliseconds: 220));
      expect(find.byKey(const ValueKey('demo:0:mainScreen')), findsNothing);
      expect(find.byKey(const ValueKey('demo:2:mainScreen')), findsOneWidget);
      expect(fades().length, 1);
      expect(fades().single.opacity.value, 1.0);

      // Switching to a coverless track fades the outgoing layer smoothly to 0.
      await tester.pumpWidget(buildBackdrop(null));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 180));
      expect(find.byKey(const ValueKey('demo:2:mainScreen')), findsOneWidget);
      expect(fades().single.opacity.value, inExclusiveRange(0.0, 1.0));

      await tester.pump(const Duration(milliseconds: 220));
      expect(find.byType(RawImage), findsNothing);
    },
  );

  testWidgets('Settings ambient switch gates and controls the three targets', (
    tester,
  ) async {
    _usePhoneSize(tester);
    final playback = PlaybackController(DemoAudioEngine());
    await tester.pumpWidget(SoneApp(demo: true, playback: playback));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    // All ambient targets enabled by default -> main screen + mini player active.
    expect(find.byType(SoneAmbientBackdrop), findsNWidgets(2));

    await tester.tap(find.byIcon(Icons.settings_outlined));
    await tester.pumpAndSettle();

    final master = find.byKey(const ValueKey('ambient-artwork-switch'));
    final checkMain = find.byKey(const ValueKey('ambient-check-main'));
    final checkMini = find.byKey(const ValueKey('ambient-check-mini'));
    final checkPlayer = find.byKey(const ValueKey('ambient-check-player'));

    expect(tester.widget<Switch>(master).value, isTrue);
    expect(tester.widget<Checkbox>(checkMain).onChanged, isNotNull);
    expect(tester.widget<Checkbox>(checkMini).onChanged, isNotNull);
    expect(tester.widget<Checkbox>(checkPlayer).onChanged, isNotNull);

    // Unchecking main removes the main screen backdrop while keeping mini.
    await tester.ensureVisible(checkMain);
    await tester.tap(checkMain);
    await tester.pumpAndSettle();
    expect(tester.widget<Checkbox>(checkMain).value, isFalse);
    expect(find.byType(SoneAmbientBackdrop), findsOneWidget);

    // Turning off master disables all 3 checkboxes and hides all backdrops.
    await tester.ensureVisible(master);
    await tester.tap(master);
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(master).value, isFalse);
    expect(tester.widget<Checkbox>(checkMain).onChanged, isNull);
    expect(tester.widget<Checkbox>(checkMini).onChanged, isNull);
    expect(tester.widget<Checkbox>(checkPlayer).onChanged, isNull);
    expect(find.byType(SoneAmbientBackdrop), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    unawaited(playback.dispose());
    await tester.pump();
  });

  testWidgets(
    'SoneAmbientBackdrop fades out immediately and monotonically on async remote miss',
    (tester) async {
      _usePhoneSize(tester);
      final pngBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAIAAADZF8uwAAABmklEQVQY0wXBy47SUBgA4P9cei8gKZcOGY3E0Yw6a5fO3qVb'
        'X8A3c+UbmGiMGyeROBoGhIIBpnJpej8tnF79PvQlHV8rmuso+s6XFDy9yMJfdrvXfWZeAuTsYLNWSd6+u5pA1J8wq3B0Xqxu'
        'fopR+ScNGy7jfPYtLImcUf9DEryxt/6oIi/H1voVk6JcTMzF104Na5Mfp1slwO3L5ug2nAvqnkaacY4Fzk+ERAZL1urB1nC'
        'gLypa3Me8WZ+lQzd1vxdW7tGVJlP5UWkJf6umIZKsjUhlPF+6pXSzKT7hze/yozTfm/Fny7IvMrufH8tTP7olL15f4ya2'
        'VjGgE35K4HEtOVupltieNUSn4cw8lNHkNF4STO3zXZSXND3CJPV0Ac06g16ww/Oh8KTw0PuHMCLGSCwUsd/dVH4o5FBImp'
        'SJMTeHQldTzH/0MDB9EZFAj+VAhSsftgCUJcoAMsO+r9oieD3SaZV3P3yuqkoQB8SGRBNhUQLS6+yAmLeMaRQgHT8wqnAF'
        'tQCgQYsBKoDLcIaAH6nWknCYTP8Dyqje6s5/+nMAAAAASUVORK5CYII=',
      );
      final completerB = Completer<Uint8List?>();
      final resolver = _FakeArtworkResolver((title) {
        if (title == 'Track A') return Future.value(pngBytes);
        return completerB.future;
      });

      final current = ValueNotifier<({String title, int artwork})>((
        title: 'Track A',
        artwork: 1,
      ));
      addTearDown(current.dispose);

      await tester.pumpWidget(
        _app(
          TrackArtworkScope(
            notifier: resolver,
            child: ValueListenableBuilder<({String title, int artwork})>(
              valueListenable: current,
              builder: (_, item, _) => SizedBox.expand(
                child: SoneAmbientBackdrop(
                  placement: AmbientBackdropPlacement.mainScreen,
                  demo: false,
                  artwork: item.artwork,
                  title: item.title,
                  artist: 'Artist',
                  album: '',
                ),
              ),
            ),
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      final initialFades = tester.widgetList<FadeTransition>(
        find.descendant(
          of: find.byType(SoneAmbientBackdrop),
          matching: find.byType(FadeTransition),
        ),
      );
      expect(initialFades, hasLength(1));
      expect(initialFades.single.opacity.value, 1.0);

      // Switch to Track B while remote lookup is still pending.
      // Old backdrop must start fading out immediately, NOT stay at 1.0.
      current.value = (title: 'Track B', artwork: 2);
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      final midOpacity = tester
          .widgetList<FadeTransition>(
            find.descendant(
              of: find.byType(SoneAmbientBackdrop),
              matching: find.byType(FadeTransition),
            ),
          )
          .single
          .opacity
          .value;
      expect(midOpacity, lessThan(0.9));
      expect(midOpacity, greaterThan(0.0));

      // Resolving Track B with null must NOT reverse opacity back up toward 1.0.
      completerB.complete(null);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      final afterMissFades = tester.widgetList<FadeTransition>(
        find.descendant(
          of: find.byType(SoneAmbientBackdrop),
          matching: find.byType(FadeTransition),
        ),
      );
      if (afterMissFades.isNotEmpty) {
        expect(afterMissFades.single.opacity.value, lessThan(midOpacity));
      }
      await tester.pump(const Duration(milliseconds: 250));
      expect(
        find.descendant(
          of: find.byType(SoneAmbientBackdrop),
          matching: find.byType(RawImage),
        ),
        findsNothing,
      );
    },
  );

  testWidgets(
    'TrackArtwork fills 300dp slot even when only 40dp thumbnail fallback is cached',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 1280);
      tester.view.devicePixelRatio = 3.25;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final pngBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAIAAADZF8uwAAABmklEQVQY0wXBy47SUBgA4P9cei8gKZcOGY3E0Yw6a5fO3qVb'
        'X8A3c+UbmGiMGyeROBoGhIIBpnJpej8tnF79PvQlHV8rmuso+s6XFDy9yMJfdrvXfWZeAuTsYLNWSd6+u5pA1J8wq3B0Xqxu'
        'fopR+ScNGy7jfPYtLImcUf9DEryxt/6oIi/H1voVk6JcTMzF104Na5Mfp1slwO3L5ug2nAvqnkaacY4Fzk+ERAZL1urB1nC'
        'gLypa3Me8WZ+lQzd1vxdW7tGVJlP5UWkJf6umIZKsjUhlPF+6pXSzKT7hze/yozTfm/Fny7IvMrufH8tTP7olL15f4ya2'
        'VjGgE35K4HEtOVupltieNUSn4cw8lNHkNF4STO3zXZSXND3CJPV0Ac06g16ww/Oh8KTw0PuHMCLGSCwUsd/dVH4o5FBImp'
        'SJMTeHQldTzH/0MDB9EZFAj+VAhSsftgCUJcoAMsO+r9oieD3SaZV3P3yuqkoQB8SGRBNhUQLS6+yAmLeMaRQgHT8wqnAF'
        'tQCgQYsBKoDLcIaAH6nWknCYTP8Dyqje6s5/+nMAAAAASUVORK5CYII=',
      );
      final resolver = _FakeArtworkResolver((_) => Future.value(pngBytes));

      final sizeNotifier = ValueNotifier<double>(40);
      addTearDown(sizeNotifier.dispose);

      // First render a 40dp list thumbnail so the 130px provider is cached.
      await tester.pumpWidget(
        _app(
          TrackArtworkScope(
            notifier: resolver,
            child: ValueListenableBuilder<double>(
              valueListenable: sizeNotifier,
              builder: (_, edge, _) => Center(
                child: TrackArtwork(
                  artwork: 1,
                  title: 'Thumb Fill',
                  artist: 'Artist',
                  album: 'Album',
                  size: edge,
                  crossfade: edge > 40,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // Now mount a 300dp player cover using the same key while hi-res decodes.
      sizeNotifier.value = 300;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final images = find.descendant(
        of: find.byType(TrackArtwork),
        matching: find.byType(Image),
      );
      expect(images, findsWidgets);
      for (final element in images.evaluate()) {
        final box = element.renderObject as RenderBox;
        expect(box.size, const Size.square(300));
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    },
  );

  testWidgets(
    'SoneAmbientBackdrop reverses smoothly without dip or flash on fast A -> null -> A and A -> B -> A',
    (tester) async {
      _usePhoneSize(tester);
      final artwork = ValueNotifier<int?>(1);
      addTearDown(artwork.dispose);

      await tester.pumpWidget(
        _app(
          ValueListenableBuilder<int?>(
            valueListenable: artwork,
            builder: (_, art, _) => SizedBox.expand(
              child: SoneAmbientBackdrop(
                placement: AmbientBackdropPlacement.mainScreen,
                demo: true,
                artwork: art,
                title: art == null ? 'Blank' : 'Track $art',
                artist: 'Artist',
                album: '',
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      List<double> backdropOpacities() => tester
          .widgetList<FadeTransition>(
            find.descendant(
              of: find.byType(SoneAmbientBackdrop),
              matching: find.byType(FadeTransition),
            ),
          )
          .map((fade) => fade.opacity.value)
          .toList(growable: false);

      expect(backdropOpacities(), [1.0]);

      // A -> null, advance halfway, then return to A: opacity must not drop to 0.
      artwork.value = null;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      final fadeOutMid = backdropOpacities().single;
      expect(fadeOutMid, inExclusiveRange(0.2, 0.99));

      artwork.value = 1;
      await tester.pump();
      final immediateReturn = backdropOpacities().single;
      expect(immediateReturn, closeTo(fadeOutMid, 0.005));
      await tester.pump(const Duration(milliseconds: 40));
      expect(backdropOpacities().single, greaterThan(immediateReturn));
      await tester.pump(const Duration(milliseconds: 400));
      expect(backdropOpacities(), [1.0]);

      // A -> B, advance halfway, then return to A: outgoing B must not flash to 1.0
      // and incoming A must not drop to 0.0.
      artwork.value = 2;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      final crossMid = backdropOpacities();
      expect(crossMid, hasLength(2));
      final aBeforeReturn = crossMid[0];
      final bBeforeReturn = crossMid[1];
      expect(aBeforeReturn, inExclusiveRange(0.2, 0.99));
      expect(bBeforeReturn, inExclusiveRange(0.01, 0.8));

      artwork.value = 1;
      await tester.pump();
      final afterReturn = backdropOpacities();
      expect(afterReturn, hasLength(2));
      // Outgoing is now B, incoming is now A.
      expect(afterReturn[0], closeTo(bBeforeReturn, 0.005));
      expect(afterReturn[1], closeTo(aBeforeReturn, 0.005));
      await tester.pump(const Duration(milliseconds: 400));
      expect(backdropOpacities(), [1.0]);
    },
  );

  testWidgets(
    'MiniPlayerReveal slides from below without fade and settles cleanly',
    (tester) async {
      _usePhoneSize(tester);
      final visible = ValueNotifier(false);
      addTearDown(visible.dispose);
      const cardKey = ValueKey('reveal-card');
      const height = 80.0;
      final restingTop = tester.view.physicalSize.height - height;

      await tester.pumpWidget(
        _app(
          Align(
            alignment: Alignment.bottomCenter,
            child: ValueListenableBuilder<bool>(
              valueListenable: visible,
              builder: (context, isVisible, _) => SizedBox(
                width: 300,
                child: MiniPlayerReveal(
                  visible: isVisible,
                  child: const SizedBox(key: cardKey, height: height),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(cardKey), findsNothing);

      visible.value = true;
      await tester.pump();
      expect(find.byKey(cardKey), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(MiniPlayerReveal),
          matching: find.byType(FadeTransition),
        ),
        findsNothing,
      );
      var previousTop = tester.getRect(find.byKey(cardKey)).top;
      expect(previousTop, greaterThan(restingTop + height));
      final steps = <double>[];
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        final top = tester.getRect(find.byKey(cardKey)).top;
        expect(top, lessThanOrEqualTo(previousTop + 0.01));
        steps.add(previousTop - top);
        previousTop = top;
      }
      expect(
        steps.first,
        lessThan(steps[steps.length ~/ 2]),
        reason: 'The card should accelerate out of the dock, not jump up',
      );
      expect(steps.last, lessThan(steps[steps.length ~/ 2]));
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.getRect(find.byKey(cardKey)).top, closeTo(restingTop, 0.1));

      visible.value = false;
      await tester.pump();
      expect(find.byKey(cardKey), findsOneWidget);
      var exitTop = tester.getRect(find.byKey(cardKey)).top;
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        final top = tester.getRect(find.byKey(cardKey)).top;
        expect(top, greaterThanOrEqualTo(exitTop - 0.01));
        exitTop = top;
      }
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(cardKey), findsNothing);
    },
  );
}

final class _FakeArtworkResolver extends ChangeNotifier
    implements RemoteArtworkResolver {
  _FakeArtworkResolver(this._loader);

  final Future<Uint8List?> Function(String title) _loader;

  @override
  int get artworkRevision => 0;

  @override
  bool get remoteArtworkEnabled => true;

  @override
  bool hasCustomArtwork(String path) => false;

  @override
  bool isKnownNoEmbedded(String path) => false;

  @override
  void markEmbeddedResult(String path, {required bool hasEmbedded}) {}

  @override
  Future<Uint8List?> readCachedRemoteArtwork({
    required String title,
    required String artist,
    required String album,
  }) async => null;

  @override
  Future<Uint8List?> readCustomArtwork(String path) async => null;

  @override
  Future<Uint8List?> resolveRemoteArtwork({
    required String title,
    required String artist,
    required String album,
    bool priority = false,
    bool Function()? isCancelled,
  }) => _loader(title);
}

void _usePhoneSize(WidgetTester tester) {
  tester.view.physicalSize = const Size(360, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Track _track(String artist) => Track(
  chatId: 1,
  messageId: 2,
  title: 'Track',
  artist: artist,
  duration: const Duration(minutes: 2),
);

Widget _app(Widget child, {ValueNotifier<bool>? reduceMotion}) => MaterialApp(
  theme: buildSoneTheme(),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: child,
  builder: reduceMotion == null
      ? null
      : (context, child) => ValueListenableBuilder<bool>(
          valueListenable: reduceMotion,
          child: child,
          builder: (context, reduced, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: reduced),
            child: child!,
          ),
        ),
);

Widget _player(
  ShellController model, {
  required bool fullPlayer,
  VoidCallback? onOpen,
}) => fullPlayer
    ? NowPlayingPage(model: model)
    : Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: ListenableBuilder(
            listenable: model,
            builder: (context, _) => model.miniPlayerVisible
                ? MiniPlayer(model: model, onOpen: onOpen ?? () {})
                : const SizedBox.shrink(),
          ),
        ),
      );
