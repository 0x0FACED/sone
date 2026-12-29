import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/library.dart';
import 'package:sone/src/platform/desktop_audio_focus.dart';
import 'package:sone/src/platform/linux_audio_route.dart';
import 'package:sone/src/playback.dart';

void main() {
  group('Linux audio routes', () {
    late Directory directory;
    late PlaybackController playback;
    late _Audio engine;
    late DesktopAudioFocus focus;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('sone-route-test-');
      engine = _Audio();
      focus = DesktopAudioFocus();
      playback = PlaybackController(engine, focus: focus);
      addTearDown(() => directory.deleteSync(recursive: true));
      addTearDown(playback.dispose);
    });

    test('only losing the currently routed output pauses', () async {
      final events = _file(directory, 'events')..createSync();
      final lists = _file(directory, 'lists')..createSync();
      final snapshot = _file(directory, 'snapshot');
      final pactl = await _executable(directory, 'pactl', r'''
case "$1" in
  subscribe) exec tail -n +1 -s .01 -f "${0%/*}/events" ;;
  -f) cat "${0%/*}/snapshot"; printf x >> "${0%/*}/lists" ;;
  *) exit 1 ;;
esac
''');
      snapshot.writeAsStringSync(_pulse(10, [10, 11, 12, 13]));
      await _play(playback);
      final monitor = LinuxAudioRouteMonitor.start(
        playback,
        onDucking: focus.update,
        pactl: pactl,
      );
      addTearDown(monitor.close);
      await _until(() => lists.lengthSync() >= 2);

      Future<void> changed(int route, List<int> sinks, String event) async {
        final before = lists.lengthSync();
        snapshot.writeAsStringSync(_pulse(route, sinks));
        events.writeAsStringSync('$event\n', mode: FileMode.append);
        await _until(() => lists.lengthSync() > before);
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }

      // Another application's stream has the same name but a different PID.
      await changed(10, [10, 12, 13], "Event 'remove' on sink #11");
      expect(engine.pauses, 0);
      // A voluntary move while the old output is healthy is not a loss.
      await changed(12, [10, 12, 13], "Event 'change' on sink-input #21");
      await changed(12, [12, 13], "Event 'remove' on sink #10");
      expect(engine.pauses, 0);
      // The server already moved Sone to the fallback by the time we read it.
      await changed(13, [13], "Event 'remove' on sink #12");
      await _until(() => playback.state.status == PlaybackStatus.paused);
      expect(engine.pauses, 1);
    });

    test(
      'only audible interruptions on the same output duck until the last ends',
      () async {
        final events = _file(directory, 'events')..createSync();
        final snapshot = _file(directory, 'snapshot');
        final pactl = await _executable(directory, 'pactl', r'''
case "$1" in
  subscribe) exec tail -n +1 -s .01 -f "${0%/*}/events" ;;
  -f) cat "${0%/*}/snapshot" ;;
  *) exit 1 ;;
esac
''');
        void update({bool voice = false, bool notification = false}) {
          snapshot.writeAsStringSync(
            _pulse(
              10,
              [10, 11],
              extra: [
                {
                  'sink': 10,
                  'corked': !voice,
                  'properties': {'application.name': 'Telegram Desktop'},
                },
                if (notification)
                  {
                    'sink': 10,
                    'corked': false,
                    'properties': {'media.role': 'event'},
                  },
                {
                  'sink': 11,
                  'corked': false,
                  'properties': {'media.role': 'phone'},
                },
                {
                  'sink': 10,
                  'corked': false,
                  'mute': true,
                  'properties': {'media.role': 'event'},
                },
                {
                  'sink': 10,
                  'corked': false,
                  'properties': {'media.role': 'music'},
                },
              ],
            ),
          );
          events.writeAsStringSync(
            "Event 'change' on sink-input #21\n",
            mode: FileMode.append,
          );
        }

        update(voice: true, notification: true);
        await _play(playback);
        var observations = 0;
        final monitor = LinuxAudioRouteMonitor.start(
          playback,
          onDucking: (duck) {
            observations++;
            focus.update(duck);
          },
          pactl: pactl,
        );
        addTearDown(monitor.close);
        await _until(() => engine.volume < 1);
        final before = observations;
        update(voice: true);
        await _until(() => observations > before);
        await playback.setVolume(0.6);
        expect(engine.volume, closeTo(0.42, 0.001));
        expect(playback.state.volume, 0.6);
        update();
        await _until(() => engine.volume == 0.6);
        update(notification: true);
        await _until(() => engine.volume < 0.6);
        await monitor.close();
        await _until(() => engine.volume == 0.6);
        expect(playback.state.status, PlaybackStatus.playing);
      },
    );

    test('native PipeWire jack loss survives an active port switch', () async {
      final events = _file(directory, 'events')..createSync();
      final ready = _file(directory, 'ready');
      _file(directory, 'initial').writeAsStringSync(
        _wire([
          _wireObject(30, 'Client', props: {'pipewire.sec.pid': pid}),
          _wireObject(
            40,
            'Node',
            props: {
              'application.name': 'Sone',
              'client.id': 30,
              'media.class': 'Stream/Output/Audio',
            },
          ),
          _wireObject(
            50,
            'Node',
            props: {
              'media.class': 'Audio/Sink',
              'device.id': 60,
              'card.profile.device': 3,
              'node.name': 'analog-stereo',
            },
          ),
          _wireObject(
            70,
            'Link',
            data: {'output-node-id': 40, 'input-node-id': 50},
          ),
          _device(headphones: true),
        ]),
      );
      final pwDump = await _executable(directory, 'pw-dump', r'''
if [ "$1" = --version ]; then
  printf 'pw-dump\nCompiled with libpipewire 1.6.12\n'
  exit
fi
root=${0%/*}
cat "$root/initial"
touch "$root/ready"
exec tail -n +1 -s .01 -f "$root/events"
''');
      await _play(playback);
      final monitor = LinuxAudioRouteMonitor.start(
        playback,
        onDucking: focus.update,
        pactl: _file(directory, 'missing-pactl').path,
        pwDump: pwDump,
      );
      addTearDown(monitor.close);
      await _until(ready.existsSync);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      events.writeAsStringSync(
        _wire([_device(headphones: false)]),
        mode: FileMode.append,
      );
      await _until(() => playback.state.status == PlaybackStatus.paused);
      expect(engine.pauses, 1);
    });

    test(
      'two Sone streams on the same sink during crossfade still detect sink loss',
      () async {
        final events = _file(directory, 'events')..createSync();
        final lists = _file(directory, 'lists')..createSync();
        final snapshot = _file(directory, 'snapshot');
        final pactl = await _executable(directory, 'pactl', r'''
case "$1" in
  subscribe) exec tail -n +1 -s .01 -f "${0%/*}/events" ;;
  -f) cat "${0%/*}/snapshot"; printf x >> "${0%/*}/lists" ;;
  *) exit 1 ;;
esac
''');
        snapshot.writeAsStringSync(
          jsonEncode({
            'sinks': [
              {'index': 10, 'name': 'output-10'},
              {'index': 11, 'name': 'output-11'},
            ],
            'clients': [
              {
                'index': 31,
                'properties': {'application.process.id': '$pid'},
              },
            ],
            'cards': [],
            'sink_inputs': [
              {
                'index': 21,
                'client': '31',
                'sink': 10,
                'properties': {'application.name': 'Sone'},
              },
              {
                'index': 22,
                'client': '31',
                'sink': 10,
                'properties': {'application.name': 'Sone'},
              },
            ],
          }),
        );
        await _play(playback);
        final monitor = LinuxAudioRouteMonitor.start(
          playback,
          onDucking: focus.update,
          pactl: pactl,
        );
        addTearDown(monitor.close);
        await _until(() => lists.lengthSync() >= 2);

        final before = lists.lengthSync();
        snapshot.writeAsStringSync(_pulse(11, [11]));
        events.writeAsStringSync(
          "Event 'remove' on sink #10\n",
          mode: FileMode.append,
        );
        await _until(() => lists.lengthSync() > before);
        await _until(() => playback.state.status == PlaybackStatus.paused);
        expect(engine.pauses, 1);
      },
    );
  }, skip: !Platform.isLinux);
}

File _file(Directory directory, String name) => File('${directory.path}/$name');

Future<String> _executable(
  Directory directory,
  String name,
  String code,
) async {
  final path = _file(directory, name)..writeAsStringSync('#!/bin/sh\n$code');
  final chmod = await Process.run('chmod', ['u+x', path.path]);
  expect(chmod.exitCode, 0, reason: '${chmod.stderr}');
  return path.path;
}

Future<void> _until(bool Function() predicate) async {
  final timer = Stopwatch()..start();
  while (!predicate()) {
    if (timer.elapsed > const Duration(seconds: 3)) {
      fail('Timed out waiting for the route observer');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

String _pulse(
  int sink,
  List<int> sinks, {
  List<Map<String, Object?>> extra = const [],
}) => jsonEncode({
  'sinks': [
    for (final id in sinks) {'index': id, 'name': 'output-$id'},
  ],
  'clients': [
    {
      'index': 31,
      'properties': {'application.process.id': '$pid'},
    },
  ],
  'cards': [],
  'sink_inputs': [
    ...extra,
    {
      'index': 20,
      'sink': 11,
      'properties': {
        'application.name': 'Sone',
        'application.process.id': '${pid + 1}',
      },
    },
    {
      'index': 21,
      'client': '31',
      'sink': sink,
      'properties': {'application.name': 'Sone'},
    },
  ],
});

Map<String, Object?> _wireObject(
  int id,
  String type, {
  Map<String, Object?> props = const {},
  Map<String, Object?> data = const {},
}) => {
  'id': id,
  'type': 'PipeWire:Interface:$type',
  'info': {'props': props, ...data},
};

String _wire(List<Map<String, Object?>> data) =>
    '${const JsonEncoder.withIndent('  ').convert(data)}\n';

Map<String, Object?> _device({required bool headphones}) => _wireObject(
  60,
  'Device',
  props: {'media.class': 'Audio/Device'},
  data: {
    'params': {
      'Route': [
        {
          'direction': 'Output',
          'device': 3,
          'name': headphones ? 'analog-headphones' : 'analog-speakers',
          'available': 'yes',
        },
      ],
      'EnumRoute': [
        {
          'direction': 'Output',
          'name': 'analog-headphones',
          'available': headphones ? 'yes' : 'no',
        },
      ],
    },
  },
);

Future<void> _play(PlaybackController playback) => playback.setQueue([
  PlayableTrack(
    const Track(
      chatId: 1,
      messageId: 1,
      title: 'Track',
      artist: 'Artist',
      duration: Duration(seconds: 10),
    ),
    () async => '/track',
  ),
]);

final class _Audio implements AudioEngine {
  var pauses = 0;
  double volume = 1;

  @override
  Stream<AudioEvent> get events => const Stream.empty();

  @override
  Future<AudioProgress> open(String localPath, int session) async =>
      AudioProgress(session, Duration.zero, const Duration(seconds: 10), true);

  @override
  Future<void> pause() async {
    ++pauses;
  }

  @override
  Future<void> play() async {}

  @override
  Future<void> stop() async {}

  @override
  Future<Duration?> seek(Duration position) async => position;

  @override
  Future<void> setVolume(double volume) async {
    this.volume = volume;
  }

  @override
  void cancelPending() {}

  @override
  Future<void> dispose() async {}
}
