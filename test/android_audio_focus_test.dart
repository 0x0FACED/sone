import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/platform/android_audio_focus.dart';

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
          'willPauseWhenDucked': true,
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

  test('loss and noisy route changes interrupt, but gain does not', () async {
    messenger.setMockMethodCallHandler(channel, (_) async => true);
    final focus = AndroidAudioFocus();
    var interruptions = 0;
    final subscription = focus.interruptions.listen((_) => interruptions++);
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
    expect(interruptions, 0);
    for (final (index, loss) in [-1, -2, -3].indexed) {
      await send('onAudioFocusChanged', [loss]);
      expect(interruptions, index + 1);
    }
    await send('onBecomingNoisy', []);
    await Future<void>.delayed(Duration.zero);
    expect(interruptions, 4);
    await focus.abandon();
  });
}
