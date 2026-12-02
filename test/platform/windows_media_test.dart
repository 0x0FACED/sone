import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/library.dart';
import 'package:sone/src/platform/windows_media.dart';
import 'package:sone/src/playback.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('dev.sone.sone/media');

  test(
    'Windows SMTC commands share queue, state and session lifetime',
    () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
      final audio = _Audio();
      final playback = PlaybackController(audio);
      addTearDown(playback.dispose);
      final service = await WindowsMediaService.start(playback);
      addTearDown(service.close);
      expect(calls.first.method, 'initialize');
      expect((calls.last.arguments as Map)['hasTrack'], isFalse);

      Future<void> command(String name) async {
        final reply = Completer<ByteData?>();
        await messenger.handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(MethodCall(name)),
          reply.complete,
        );
        expect(channel.codec.decodeEnvelope((await reply.future)!), isNull);
        await Future<void>.delayed(Duration.zero);
      }

      Map<Object?, Object?> state() =>
          calls.lastWhere((call) => call.method == 'updateState').arguments
              as Map<Object?, Object?>;

      await playback.setQueue([_track(1), _track(2), _track(3)]);
      await Future<void>.delayed(Duration.zero);
      expect(state()['status'], 'playing');
      expect(state()['title'], 'Track 1');
      expect(state()['canPrevious'], isTrue);
      await command('pause');
      expect(playback.state.status, PlaybackStatus.paused);
      expect(state()['status'], 'paused');
      expect(audio.playing, isFalse);
      await command('next');
      expect(playback.state.track!.messageId, 2);
      expect(state()['title'], 'Track 2');
      await command('play');
      expect(playback.state.status, PlaybackStatus.playing);
      await playback.seek(const Duration(seconds: 5));
      await command('previous');
      expect(playback.state.track!.messageId, 2);
      expect(playback.state.position, Duration.zero);
      await command('previous');
      expect(playback.state.track!.messageId, 1);
      await command('stop');
      expect(playback.state.status, PlaybackStatus.stopped);
      expect(state()['status'], 'stopped');
      await command('play');
      expect(playback.state.status, PlaybackStatus.playing);
      expect(calls.where((call) => call.method == 'initialize'), hasLength(1));
      await service.close();
      await service.close();
      expect(calls.last.method, 'dispose');
      expect(calls.where((call) => call.method == 'dispose'), hasLength(1));
      final afterClose = calls.length;
      await playback.pause();
      await Future<void>.delayed(Duration.zero);
      expect(calls, hasLength(afterClose));
    },
  );

  test('Windows initialization failure releases the native session', () async {
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'initialize') {
        throw PlatformException(code: 'media_session', message: 'Unavailable');
      }
      return null;
    });
    final playback = PlaybackController(_Audio());
    addTearDown(playback.dispose);
    await expectLater(
      WindowsMediaService.start(playback),
      throwsA(isA<PlatformException>()),
    );
    expect(calls, ['initialize', 'dispose']);
  });

  test(
    'Windows first publication failure releases the native session',
    () async {
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'updateState') {
          throw PlatformException(
            code: 'media_session',
            message: 'Unavailable',
          );
        }
        return null;
      });
      final playback = PlaybackController(_Audio());
      addTearDown(playback.dispose);
      await expectLater(
        WindowsMediaService.start(playback),
        throwsA(isA<PlatformException>()),
      );
      expect(calls, ['initialize', 'updateState', 'dispose']);
    },
  );
}

PlayableTrack _track(int id) => PlayableTrack(
  Track(
    chatId: 1,
    messageId: id,
    title: 'Track $id',
    artist: 'Artist',
    duration: const Duration(minutes: 1),
  ),
  () async => '/track_$id',
);

final class _Audio implements AudioEngine {
  bool playing = false;

  @override
  Stream<AudioEvent> get events => const Stream.empty();

  @override
  Future<AudioProgress> open(String localPath, int session) async =>
      AudioProgress(session, Duration.zero, const Duration(minutes: 1), true);

  @override
  Future<void> play() async {
    playing = true;
  }

  @override
  Future<void> pause() async {
    playing = false;
  }

  @override
  Future<void> stop() => pause();

  @override
  Future<Duration> seek(Duration position) async => position;

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> dispose() => stop();

  @override
  void cancelPending() {}
}
