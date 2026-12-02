import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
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
      Map<Object?, Object?>? published;
      var stoppedSessions = 0;
      messenger.setMockMethodCallHandler(handler, (call) async {
        if (call.method == 'setState') {
          final args = call.arguments as Map<Object?, Object?>;
          published = args['state'] as Map<Object?, Object?>;
        } else if (call.method == 'stopService') {
          stoppedSessions++;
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
        await Future<void>.delayed(Duration.zero);
      }

      await playback.setQueue([_track(1), _track(2), _track(3)]);
      await Future<void>.delayed(Duration.zero);
      expect(published!['playing'], isTrue);
      expect(published!['systemActions'], contains(MediaAction.stop.index));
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
      final beforeStop = stoppedSessions;
      await command('stop');
      expect(playback.state.status, PlaybackStatus.stopped);
      expect(audio.playing, isFalse);
      expect(published!['playing'], isFalse);
      expect(published!['processingState'], AudioProcessingState.ready.index);
      expect(stoppedSessions, beforeStop);
      await command('play');
      expect(playback.state.status, PlaybackStatus.playing);
      await service.close();
      await Future<void>.delayed(Duration.zero);
      expect(published!['processingState'], AudioProcessingState.idle.index);
      expect(stoppedSessions, beforeStop + 1);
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
