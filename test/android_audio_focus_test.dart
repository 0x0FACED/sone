import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/platform/android_audio_focus.dart';
import 'package:sone/src/playback.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('com.ryanheise.android_audio_manager');

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('denial abandons the request cached by audio_session', () async {
    var cached = false;
    var granted = false;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'abandonAudioFocus') {
        cached = false;
        return true;
      }
      expect(call.method, 'requestAudioFocus');
      expect(call.arguments, [
        {
          'gainType': 1,
          'audioAttributes': {'contentType': 2, 'flags': 0, 'usage': 1},
          'willPauseWhenDucked': false,
        },
      ]);
      // The pinned Android plugin returns true if a request is already cached,
      // even when that request previously failed.
      if (cached) return true;
      cached = true;
      return granted;
    });
    final focus = AndroidAudioFocus();

    expect(await focus.request(() => true), isFalse);
    expect(await focus.request(() => true), isFalse);
    granted = true;
    expect(await focus.request(() => true), isTrue);
    await focus.abandon();
    expect(calls, [
      'requestAudioFocus',
      'abandonAudioFocus',
      'requestAudioFocus',
      'abandonAudioFocus',
      'requestAudioFocus',
      'abandonAudioFocus',
    ]);
  });

  test(
    'maps focus changes to duck, transient pause, hard pause, and restore',
    () async {
      messenger.setMockMethodCallHandler(channel, (_) async => true);
      final focus = AndroidAudioFocus();
      final events = <PlaybackFocusEvent>[];
      final subscription = focus.interruptions.listen(events.add);
      addTearDown(subscription.cancel);
      expect(await focus.request(() => true), isTrue);

      Future<void> send(String event, List<int> args) async {
        await messenger.handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(MethodCall(event, args)),
          null,
        );
      }

      await send('onAudioFocusChanged', [1]);
      events.clear();
      await send('onAudioFocusChanged', [-3]);
      expect(events, [PlaybackFocusEvent.duck]);
      await send('onAudioFocusChanged', [-2]);
      expect(events, [
        PlaybackFocusEvent.duck,
        PlaybackFocusEvent.transientPause,
      ]);
      await send('onAudioFocusChanged', [1]);
      expect(events, [
        PlaybackFocusEvent.duck,
        PlaybackFocusEvent.transientPause,
        PlaybackFocusEvent.restore,
      ]);
      await send('onAudioFocusChanged', [-1]);
      expect(events, [
        PlaybackFocusEvent.duck,
        PlaybackFocusEvent.transientPause,
        PlaybackFocusEvent.restore,
        PlaybackFocusEvent.pause,
      ]);
      await send('onBecomingNoisy', []);
      await Future<void>.delayed(Duration.zero);
      expect(events, [
        PlaybackFocusEvent.duck,
        PlaybackFocusEvent.transientPause,
        PlaybackFocusEvent.restore,
        PlaybackFocusEvent.pause,
        PlaybackFocusEvent.pause,
      ]);
      await focus.abandon();
    },
  );
}
