import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/library.dart';
import 'package:sone/src/platform/mpris.dart';
import 'package:sone/src/playback.dart';

const _name = 'org.mpris.MediaPlayer2.sone';
const _root = 'org.mpris.MediaPlayer2';
const _player = 'org.mpris.MediaPlayer2.Player';
const _length = Duration(microseconds: 8123456);

void main() {
  late _AudioFixture audio;
  late PlaybackController playback;
  late DBusAddress address;
  late DBusClient client;
  late MprisService service;
  late DBusRemoteObject remote;

  setUp(() async {
    audio = _AudioFixture();
    playback = PlaybackController(audio);
    addTearDown(playback.dispose);

    final server = DBusServer();
    addTearDown(server.close);
    address = await server.listenAddress(
      DBusAddress.unix(dir: Directory.systemTemp),
    );
    client = DBusClient(address);
    addTearDown(client.close);
    service = await MprisService.start(playback, address: address);
    addTearDown(service.close);
    remote = DBusRemoteObject(
      client,
      name: _name,
      path: DBusObjectPath('/org/mpris/MediaPlayer2'),
    );
  });

  Future<DBusMethodSuccessResponse> command(
    String name, [
    List<DBusValue> args = const [],
  ]) =>
      remote.callMethod(_player, name, args, replySignature: DBusSignature(''));

  Future<Map<String, DBusValue>> metadata() async =>
      (await remote.getProperty(_player, 'Metadata')).asStringVariantDict();

  Future<DBusObjectPath> currentTrackId() async =>
      (await metadata())['mpris:trackid']!.asObjectPath();

  Future<int> position() async =>
      (await remote.getProperty(_player, 'Position')).asInt64();

  test(
    'publishes truthful capabilities and enforces protocol signatures',
    () async {
      final introspection = await remote.introspect();
      final root = introspection.interfaces.singleWhere((i) => i.name == _root);
      final player = introspection.interfaces.singleWhere(
        (i) => i.name == _player,
      );
      expect(
        root.methods.map((m) => m.name),
        unorderedEquals(['Raise', 'Quit']),
      );
      expect(
        player.methods
            .singleWhere((m) => m.name == 'SetPosition')
            .inputSignature,
        DBusSignature('ox'),
      );
      expect(player.signals.single.signature, DBusSignature('x'));
      for (final name in ['Volume', 'Rate', 'LoopStatus', 'Shuffle']) {
        expect(
          player.properties.singleWhere((p) => p.name == name).access,
          DBusPropertyAccess.readwrite,
        );
      }

      final rootProperties = await remote.getAllProperties(_root);
      expect(rootProperties['Identity'], const DBusString('Sone'));
      expect(rootProperties['DesktopEntry'], const DBusString('dev.sone.sone'));
      expect(rootProperties['CanQuit'], const DBusBoolean(false));
      expect(rootProperties['CanRaise'], const DBusBoolean(false));
      expect(rootProperties['HasTrackList'], const DBusBoolean(false));
      expect(rootProperties['SupportedUriSchemes']!.asStringArray(), isEmpty);
      expect(rootProperties['SupportedMimeTypes']!.asStringArray(), isEmpty);
      final initial = await remote.getAllProperties(_player);
      expect(initial['PlaybackStatus'], const DBusString('Stopped'));
      expect(initial['LoopStatus'], const DBusString('None'));
      expect(initial['Shuffle'], const DBusBoolean(false));
      expect(initial['Position'], const DBusInt64(0));
      expect(initial['CanPlay'], const DBusBoolean(false));
      expect(initial['CanPause'], const DBusBoolean(false));
      expect(initial['CanSeek'], const DBusBoolean(false));
      expect(initial['CanControl'], const DBusBoolean(true));
      expect(initial['Rate'], const DBusDouble(1));
      expect(initial['MinimumRate'], const DBusDouble(0.5));
      expect(initial['MaximumRate'], const DBusDouble(2));
      expect(initial['Metadata']!.asStringVariantDict(), isEmpty);

      for (final name in ['Raise', 'Quit']) {
        await expectLater(
          remote.callMethod(_root, name, []),
          throwsA(isA<DBusNotSupportedException>()),
        );
      }
      await expectLater(
        command('OpenUri', [const DBusString('https://example.invalid/audio')]),
        throwsA(isA<DBusNotSupportedException>()),
      );
      await expectLater(
        command('PlayPause'),
        throwsA(isA<DBusNotSupportedException>()),
      );
      await expectLater(
        command('Play', [const DBusBoolean(true)]),
        throwsA(isA<DBusInvalidArgsException>()),
      );
      await expectLater(
        command('Seek', [const DBusInt32(4)]),
        throwsA(isA<DBusInvalidArgsException>()),
      );
      await expectLater(
        command('SetPosition', [
          const DBusString('/track'),
          const DBusInt64(4),
        ]),
        throwsA(isA<DBusInvalidArgsException>()),
      );
      await expectLater(
        remote.setProperty(_player, 'Position', const DBusInt64(5)),
        throwsA(isA<DBusPropertyReadOnlyException>()),
      );
      await expectLater(
        remote.setProperty(_player, 'Volume', const DBusInt64(1)),
        throwsA(isA<DBusInvalidArgsException>()),
      );
      await expectLater(
        remote.setProperty(_player, 'Volume', const DBusDouble(double.nan)),
        throwsA(isA<DBusInvalidArgsException>()),
      );
      await expectLater(
        remote.setProperty(_player, 'LoopStatus', const DBusString('Unknown')),
        throwsA(isA<DBusInvalidArgsException>()),
      );
      await expectLater(
        remote.setProperty(_player, 'Shuffle', const DBusInt32(1)),
        throwsA(isA<DBusInvalidArgsException>()),
      );
    },
  );

  test(
    'controls the same queue and ignores stale and invalid absolute seeks',
    () async {
      const negativeChatId = -0x7fffffffffffffff - 1;
      const positiveChatId = 0x7fffffffffffffff;
      await playback.setQueue([
        _track(negativeChatId, -8),
        _track(positiveChatId, -8),
        _track(positiveChatId, 8),
      ], play: false);
      final first = await currentTrackId();
      expect(first.value, isNot(startsWith('/org/mpris/')));
      expect(first.signature, DBusSignature('o'));
      expect(await metadata(), {
        'mpris:trackid': first,
        'mpris:length': const DBusInt64(8123456),
        'xesam:title': const DBusString('Night Drive'),
        'xesam:artist': DBusArray.string(['Neon Coast']),
      });

      var properties = await remote.getAllProperties(_player);
      expect(properties['CanGoPrevious'], const DBusBoolean(false));
      expect(properties['CanGoNext'], const DBusBoolean(true));
      expect(properties['CanPlay'], const DBusBoolean(true));
      expect(properties['CanPause'], const DBusBoolean(true));
      expect(properties['CanSeek'], const DBusBoolean(true));
      await command('PlayPause');
      expect(playback.state.status, PlaybackStatus.playing);
      await command('Pause');
      expect(playback.state.status, PlaybackStatus.paused);
      await command('Next');
      expect(playback.state.status, PlaybackStatus.paused);
      final second = await currentTrackId();
      expect(second, isNot(first));

      await command('SetPosition', [first, const DBusInt64(1500001)]);
      await command('SetPosition', [second, const DBusInt64(8123457)]);
      await command('SetPosition', [second, const DBusInt64(-1)]);
      expect(await position(), 0);
      await command('SetPosition', [second, const DBusInt64(1500001)]);
      expect(await position(), 1500001);
      await command('Seek', [const DBusInt64(-0x7fffffffffffffff - 1)]);
      expect(await position(), 0);
      await command('Seek', [const DBusInt64(1500002)]);
      expect(await position(), 1500002);
      await command('Seek', [const DBusInt64(0x7fffffffffffffff)]);
      expect(await position(), 0);
      expect(await currentTrackId(), isNot(anyOf(first, second)));

      properties = await remote.getAllProperties(_player);
      expect(properties['CanGoPrevious'], const DBusBoolean(true));
      expect(properties['CanGoNext'], const DBusBoolean(false));
      await command('Play');
      expect(playback.state.status, PlaybackStatus.playing);
      await expectLater(
        remote.setProperty(_player, 'Rate', const DBusDouble(2.5)),
        throwsA(isA<DBusInvalidArgsException>()),
      );
      await remote.setProperty(_player, 'Rate', const DBusDouble(1.5));
      expect(playback.state.playbackRate, 1.5);
      expect(await remote.getProperty(_player, 'Rate'), const DBusDouble(1.5));
      await remote.setProperty(_player, 'Rate', const DBusDouble(0));
      expect(playback.state.status, PlaybackStatus.paused);
      expect(await remote.getProperty(_player, 'Rate'), const DBusDouble(1.5));
      await command('Stop');
      await command('Previous');
      expect(playback.state.status, PlaybackStatus.stopped);
      expect(await currentTrackId(), second);
      await command('Previous');
      expect(await currentTrackId(), first);
    },
  );

  test('mirrors loop and shuffle and follows the edited queue', () async {
    final first = _track(42, 1);
    final second = _track(42, 2);
    final last = _track(42, 3);
    await playback.setQueue([first, second, last], play: false);
    await remote.setProperty(_player, 'Shuffle', const DBusBoolean(true));
    expect(playback.state.shuffle, isTrue);
    final currentOrder = playback.state.upcoming;
    playback.moveUpcoming(1, 0);
    await command('Next');
    expect(playback.state.track, same(currentOrder.last));
    expect(playback.state.status, PlaybackStatus.paused);
    await command('Next');
    expect(playback.state.canNext, isFalse);

    await remote.setProperty(
      _player,
      'LoopStatus',
      const DBusString('Playlist'),
    );
    expect(playback.state.repeat, RepeatMode.all);
    expect(
      await remote.getProperty(_player, 'CanGoNext'),
      const DBusBoolean(true),
    );
    await command('Next');
    expect(playback.state.track, same(first.track));

    final loopChanged = remote.propertiesChanged.firstWhere(
      (signal) =>
          signal.propertiesInterface == _player &&
          signal.changedProperties['LoopStatus'] == const DBusString('Track'),
    );
    await client.ping();
    playback.setRepeat(RepeatMode.one);
    playback.setShuffle(false);
    await loopChanged;
    expect(
      await remote.getProperty(_player, 'Shuffle'),
      const DBusBoolean(false),
    );
  });

  test(
    'publishes meaningful changes and committed seeks, not position ticks',
    () async {
      await client.ping();
      final changes = <Map<String, DBusValue>>[];
      final seekable = Completer<void>();
      final playing = Completer<void>();
      final volumeChanged = Completer<void>();
      final subscription = remote.propertiesChanged.listen((signal) {
        if (signal.propertiesInterface != _player) return;
        final properties = signal.changedProperties;
        changes.add(properties);
        if (properties['CanSeek'] == const DBusBoolean(true)) {
          seekable.complete();
        }
        if (properties['PlaybackStatus'] == const DBusString('Playing')) {
          playing.complete();
        }
        if (properties['Volume'] == const DBusDouble(0)) {
          volumeChanged.complete();
        }
      });
      addTearDown(subscription.cancel);
      final seeks = StreamIterator(
        DBusRemoteObjectSignalStream(
          object: remote,
          interface: _player,
          name: 'Seeked',
          signature: DBusSignature('x'),
        ),
      );
      addTearDown(seeks.cancel);
      final firstSeek = seeks.moveNext();
      // The same connection's round trip puts both AddMatch calls ahead of data.
      await client.ping();

      await playback.setQueue([_track(-42, 8)]);
      await Future.wait([seekable.future, playing.future]);
      expect(changes.any((change) => change.containsKey('Metadata')), isTrue);
      final baseline = changes.length;
      const sample = Duration(microseconds: 1234567);
      final tick = playback.changes.firstWhere(
        (state) => state.position == sample,
      );
      audio.progress(sample);
      await tick;
      expect(await position(), 1234567);
      await remote.setProperty(_player, 'Volume', const DBusDouble(-0.5));
      await volumeChanged.future;
      expect(changes.skip(baseline), [
        {'Volume': const DBusDouble(0)},
      ]);
      expect(await remote.getProperty(_player, 'Volume'), const DBusDouble(0));

      await command('Seek', [const DBusInt64(-234566)]);
      expect(await firstSeek, isTrue);
      expect(seeks.current.values, [const DBusInt64(1000001)]);

      final secondSeek = seeks.moveNext();
      audio.committedSeekPosition = const Duration(microseconds: 2045999);
      await playback.seek(const Duration(microseconds: 2046000));
      expect(await secondSeek, isTrue);
      expect(seeks.current.values, [const DBusInt64(2045999)]);
      expect(await position(), 2045999);
    },
  );

  test(
    'fails on a name collision rather than queuing or replacing the owner',
    () async {
      final owner = await client.getNameOwner(_name);
      expect(owner, isNotNull);
      await expectLater(
        MprisService.start(playback, address: address),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('already in use'),
          ),
        ),
      );
      expect(await client.getNameOwner(_name), owner);
      expect(await client.listQueuedOwners(_name), [owner]);
      await service.close();
      expect(await client.nameHasOwner(_name), isFalse);
    },
  );

  test(
    'supports Raise, effectiveArtists, and mpris:artUrl lifecycle',
    () async {
      await service.close();
      var raised = 0;
      final pngBytes = Uint8List.fromList([
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, // PNG header
        0x00, 0x00, 0x00, 0x0D,
      ]);
      final jpgBytes = Uint8List.fromList([
        0xFF, 0xD8, 0xFF, 0xE0, // JPEG header
        0x00, 0x10, 0x4A, 0x46,
      ]);
      var currentArt = pngBytes;

      final customService = await MprisService.start(
        playback,
        address: address,
        onRaise: () async {
          raised++;
        },
        resolveArtwork: (_) async => currentArt,
      );
      addTearDown(customService.close);

      final rootProperties = await remote.getAllProperties(_root);
      expect(rootProperties['CanRaise'], const DBusBoolean(true));
      expect(rootProperties['DesktopEntry'], const DBusString('dev.sone.sone'));
      await remote.callMethod(
        _root,
        'Raise',
        [],
        replySignature: DBusSignature(''),
      );
      expect(raised, 1);

      final properties = StreamIterator(remote.propertiesChanged);
      addTearDown(properties.cancel);

      await playback.setQueue([
        PlayableTrack(
          Track(
            chatId: 1,
            messageId: 42,
            title: 'Dual Signal',
            artist: 'Alice, Bob',
            album: 'Noctalia',
            duration: _length,
            artists: const ['Alice', 'Bob'],
          ),
          () async => '/local/dual.flac',
        ),
      ]);
      await playback.play();

      // Wait until async artwork resolution emits mpris:artUrl.
      String? artUrl;
      while (artUrl == null && await properties.moveNext()) {
        final meta = properties.current.changedProperties['Metadata'];
        if (meta == null) continue;
        artUrl = meta.asStringVariantDict()['mpris:artUrl']?.asString();
      }
      expect(artUrl, isNotNull);
      final artUri = Uri.parse(artUrl!);
      expect(artUri.scheme, 'file');
      expect(artUri.path, endsWith('.png'));
      final firstFile = File(artUri.toFilePath());
      expect(firstFile.existsSync(), isTrue);

      final meta = await metadata();
      expect(meta['xesam:artist']!.asStringArray(), ['Alice', 'Bob']);
      expect(meta['mpris:artUrl'], DBusString(artUrl));

      // Refresh artwork with JPEG bytes and verify the temp file updates.
      currentArt = jpgBytes;
      customService.refreshArtwork();
      String? refreshedArtUrl;
      while (refreshedArtUrl == null && await properties.moveNext()) {
        final updated = properties.current.changedProperties['Metadata'];
        if (updated == null) continue;
        final candidate = updated
            .asStringVariantDict()['mpris:artUrl']
            ?.asString();
        if (candidate != null && candidate != artUrl) {
          refreshedArtUrl = candidate;
        }
      }
      expect(refreshedArtUrl, isNotNull);
      final refreshedUri = Uri.parse(refreshedArtUrl!);
      expect(refreshedUri.path, endsWith('.jpg'));
      final secondFile = File(refreshedUri.toFilePath());
      expect(secondFile.existsSync(), isTrue);

      await customService.close();
      expect(secondFile.existsSync(), isFalse);
    },
  );
}

PlayableTrack _track(int chatId, int messageId) => PlayableTrack(
  Track(
    chatId: chatId,
    messageId: messageId,
    title: 'Night Drive',
    artist: 'Neon Coast',
    duration: _length,
  ),
  () async => '/local/selected.flac',
);

final class _AudioFixture implements AudioEngine {
  final _events = StreamController<AudioEvent>.broadcast();
  late int _session;
  Duration? committedSeekPosition;

  @override
  Stream<AudioEvent> get events => _events.stream;

  @override
  Future<AudioProgress> open(String localPath, int session) async {
    _session = session;
    return AudioProgress(session, Duration.zero, _length, true);
  }

  void progress(Duration position) {
    _events.add(AudioProgress(_session, position, _length, true));
  }

  @override
  Future<Duration> seek(Duration position) async =>
      committedSeekPosition ?? position;

  @override
  Future<void> play() async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> setVolume(double volume) async {}

  @override
  void cancelPending() {}

  @override
  Future<void> dispose() async {
    await _events.close();
  }
}
