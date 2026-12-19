import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/library.dart';
import 'package:sone/src/platform/android_audio_focus.dart';
import 'package:sone/src/platform/audio_service_media.dart';
import 'package:sone/src/playback.dart';

import 'support/media_cache_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const client = MethodChannel('com.ryanheise.audio_service.client.methods');
  const handler = MethodChannel('com.ryanheise.audio_service.handler.methods');
  const androidFocus = MethodChannel('com.ryanheise.android_audio_manager');
  const paths = MethodChannel('plugins.flutter.io/path_provider');

  test(
    'Android media resume waits for foreground and rolls back on denial',
    () async {
      final temporary = await Directory.systemTemp.createTemp(
        'sone_media_test',
      );
      addTearDown(() => temporary.delete(recursive: true));
      messenger.setMockMethodCallHandler(paths, (_) async => temporary.path);
      final cacheDatabase = MediaCacheDatabase(temporary);
      addTearDown(cacheDatabase.close);
      final audio = _Audio();
      final focus = AndroidAudioFocus();
      final playback = PlaybackController(audio, focus: focus);
      addTearDown(playback.dispose);
      final promotion = Completer<void>();
      final acknowledge = Completer<void>();
      final ready =
          StreamController<({bool playing, double speed})>.broadcast();
      addTearDown(ready.close);
      var focusGranted = false;
      var focusRequests = 0;
      var focusReleases = 0;
      var foreground = false;
      messenger.setMockMethodCallHandler(client, (call) async {
        expect(call.method, 'configure');
        final args = call.arguments as Map<Object?, Object?>;
        final config = args['config'] as Map<Object?, Object?>;
        expect(config['androidStopForegroundOnPause'], isTrue);
        return null;
      });
      messenger.setMockMethodCallHandler(handler, (call) async {
        if (call.method != 'setState') return null;
        final args = call.arguments as Map<Object?, Object?>;
        final state = args['state'] as Map<Object?, Object?>;
        final playing = state['playing'] as bool;
        final speed = state['speed'] as double;
        if (state['processingState'] == AudioProcessingState.buffering.index &&
            playing) {
          expect(speed, 0.0);
          if (!promotion.isCompleted) {
            promotion.complete();
            await acknowledge.future;
          }
        }
        foreground = playing;
        if (state['processingState'] == AudioProcessingState.ready.index) {
          ready.add((playing: playing, speed: speed));
        }
        return null;
      });
      messenger.setMockMethodCallHandler(androidFocus, (call) async {
        if (call.method == 'requestAudioFocus') {
          expect(foreground, isTrue);
          expect(audio.playing, isFalse);
          focusRequests++;
          return focusGranted;
        }
        expect(call.method, 'abandonAudioFocus');
        focusReleases++;
        return true;
      });
      final service = await AndroidMediaService.start(playback, focus: focus);
      addTearDown(service.close);
      await cacheDatabase.ready;
      final selected = playback.setQueue([
        PlayableTrack(
          const Track(
            chatId: 1,
            messageId: 1,
            title: 'Track',
            artist: 'Artist',
            duration: Duration(minutes: 1),
          ),
          () async => '/track',
        ),
      ]);
      await promotion.future;
      expect(audio.playing, isFalse);
      expect(focusRequests, 0);
      final cancelled = playback.pause();
      final cancelledState = ready.stream.firstWhere((state) => !state.playing);
      acknowledge.complete();
      await Future.wait([selected, cancelled]);
      expect(await cancelledState, (playing: false, speed: 0.0));
      expect(foreground, isFalse);
      expect(focusRequests, 0);

      Future<void> mediaCommand(String command) async {
        await messenger.handlePlatformMessage(
          handler.name,
          handler.codec.encodeMethodCall(MethodCall(command)),
          null,
        );
      }

      final denied = ready.stream.firstWhere((state) => !state.playing);
      await mediaCommand('play');
      expect(await denied, (playing: false, speed: 0.0));
      expect(playback.state.status, PlaybackStatus.paused);
      expect(playback.state.error, isA<PlaybackException>());
      expect(foreground, isFalse);
      expect(focusRequests, 1);
      expect(focusReleases, 1);

      focusGranted = true;
      final started = ready.stream.firstWhere((state) => state.playing);
      await mediaCommand('play');
      expect(await started, (playing: true, speed: 1.0));
      expect(audio.playing, isTrue);
      expect(focusRequests, 2);
      final speedChanged = ready.stream.firstWhere(
        (state) => state.playing && state.speed == 1.5,
      );
      await playback.setPlaybackRate(1.5);
      expect(await speedChanged, (playing: true, speed: 1.5));
      final paused = ready.stream.firstWhere((state) => !state.playing);
      await mediaCommand('pause');
      expect(await paused, (playing: false, speed: 0.0));
      expect(audio.playing, isFalse);
      expect(foreground, isFalse);
      expect(focusReleases, 2);
    },
  );
}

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
