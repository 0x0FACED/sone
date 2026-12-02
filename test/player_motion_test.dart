import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/l10n/generated/app_localizations.dart';
import 'package:sone/src/library.dart';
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
