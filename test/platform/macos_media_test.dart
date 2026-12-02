import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:audio_service_platform_interface/audio_service_platform_interface.dart';
import 'package:audio_service_platform_interface/method_channel_audio_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/library.dart';
import 'package:sone/src/platform/audio_service_media.dart';
import 'package:sone/src/playback.dart';

import '../support/media_cache_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const client = MethodChannel('com.ryanheise.audio_service.client.methods');
  const handler = MethodChannel('com.ryanheise.audio_service.handler.methods');
  const paths = MethodChannel('plugins.flutter.io/path_provider');

  test(
    'macOS remote transport shares the controller and survives stop',
    () async {
      final temporary = await Directory.systemTemp.createTemp(
        'sone_macos_media',
      );
      addTearDown(() => temporary.delete(recursive: true));
      messenger.setMockMethodCallHandler(paths, (_) async => temporary.path);
      final cacheDatabase = MediaCacheDatabase(temporary);
      addTearDown(cacheDatabase.close);
      messenger.setMockMethodCallHandler(client, (_) async => null);
      // On Linux and Windows the plugin defaults to a no-op transport.
      final previousPlatform = AudioServicePlatform.instance;
      AudioServicePlatform.instance = MethodChannelAudioService();
      addTearDown(() => AudioServicePlatform.instance = previousPlatform);
      final states = StreamController<Map<Object?, Object?>>.broadcast();
      addTearDown(states.close);
      final detached = Completer<void>();
      messenger.setMockMethodCallHandler(handler, (call) async {
        if (call.method == 'setState') {
          final args = call.arguments as Map<Object?, Object?>;
          states.add(args['state'] as Map<Object?, Object?>);
        } else if (call.method == 'stopService' && !detached.isCompleted) {
          detached.complete();
        }
        return null;
      });
      final audio = _Audio();
      final playback = PlaybackController(audio);
      addTearDown(playback.dispose);
      final service = await MacOSMediaService.start(
        playback,
        resolveArtwork: (_) async => null,
      );
      addTearDown(service.close);
      await cacheDatabase.ready;

      Future<void> command(String name) async {
        final reply = Completer<ByteData?>();
        await messenger.handlePlatformMessage(
          handler.name,
          handler.codec.encodeMethodCall(MethodCall(name)),
          reply.complete,
        );
        expect(handler.codec.decodeEnvelope((await reply.future)!), isNull);
      }

      final playingReady = states.stream.firstWhere(
        (state) =>
            state['playing'] == true &&
            state['processingState'] == AudioProcessingState.ready.index,
      );
      await playback.setQueue([_track(1), _track(2), _track(3)]);
      expect(
        (await playingReady)['systemActions'],
        contains(MediaAction.stop.index),
      );
      await command('pause');
      expect(playback.state.status, PlaybackStatus.paused);
      expect(audio.playing, isFalse);
      await command('skipToNext');
      expect(playback.state.track!.messageId, 2);
      await command('play');
      expect(playback.state.status, PlaybackStatus.playing);
      await playback.seek(const Duration(seconds: 5));
      await command('skipToPrevious');
      expect(playback.state.track!.messageId, 2);
      expect(playback.state.position, Duration.zero);
      await command('skipToPrevious');
      expect(playback.state.track!.messageId, 1);
      // Unlike Pause, Stop rewinds and unloads the track, disabling seek.
      final stoppedReady = states.stream.firstWhere(
        (state) =>
            state['playing'] == false &&
            state['processingState'] == AudioProcessingState.ready.index &&
            !(state['systemActions'] as List<Object?>).contains(
              MediaAction.seek.index,
            ),
      );
      await command('stop');
      expect(playback.state.status, PlaybackStatus.stopped);
      expect(audio.playing, isFalse);
      await stoppedReady;
      expect(detached.isCompleted, isFalse);
      await command('play');
      expect(playback.state.status, PlaybackStatus.playing);
      final idle = states.stream.firstWhere(
        (state) => state['processingState'] == AudioProcessingState.idle.index,
      );
      await service.close();
      await idle;
      await detached.future;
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
