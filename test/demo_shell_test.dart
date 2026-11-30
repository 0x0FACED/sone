import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/playback.dart';
import 'package:sone/src/shell/demo_audio.dart';
import 'package:sone/src/shell/library_view.dart';
import 'package:sone/src/shell/workspace.dart';

void main() {
  testWidgets('demo library is populated on first frame', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      SoneApp(
        demo: true,
        playback: PlaybackController(DemoAudioEngine(), advanceOnEnd: true),
      ),
    );
    await tester.pumpAndSettle();

    final model = tester.widget<LibraryView>(find.byType(LibraryView)).model;
    expect(model.allTracks, hasLength(192));
    expect(model.visibleTracks, hasLength(192));
    expect(find.text('Midnight Signals'), findsOneWidget);
    expect(find.textContaining('No tracks in this source'), findsNothing);
  });

  testWidgets('demo playlist grid fits its cards', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      SoneApp(
        demo: true,
        playback: PlaybackController(DemoAudioEngine(), advanceOnEnd: true),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Playlists'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('Night Routes'), findsWidgets);
    expect(find.text('Focus'), findsWidgets);
  });
}
