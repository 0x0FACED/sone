import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/l10n/generated/app_localizations.dart';
import 'package:sone/src/library.dart';
import 'package:sone/src/playback.dart';
import 'package:sone/src/shell/artwork.dart';
import 'package:sone/src/shell/demo_audio.dart';
import 'package:sone/src/shell/design.dart';
import 'package:sone/src/shell/model.dart';
import 'package:sone/src/shell/player_view.dart';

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

Widget _player(ShellController model, {required bool fullPlayer}) => fullPlayer
    ? NowPlayingPage(model: model)
    : Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: ListenableBuilder(
            listenable: model,
            builder: (context, _) => MiniPlayer(model: model, onOpen: () {}),
          ),
        ),
      );
