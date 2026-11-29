import 'dart:async';

import 'package:dbus/dbus.dart';

import '../library.dart';
import '../playback.dart';

const _busName = 'org.mpris.MediaPlayer2.sone';
const _root = 'org.mpris.MediaPlayer2';
const _player = 'org.mpris.MediaPlayer2.Player';

final class MprisService {
  MprisService._(this._client, this._object);

  final DBusClient _client;
  final _MprisObject _object;
  Future<void>? _closing;

  /// Publishes Sone on the session bus unless a private bus is provided.
  static Future<MprisService> start(
    PlaybackController playback, {
    DBusAddress? address,
  }) async {
    final DBusClient client;
    try {
      client = address == null ? DBusClient.session() : DBusClient(address);
    } catch (_) {
      throw StateError('Could not open the D-Bus session bus.');
    }
    final object = _MprisObject(playback);
    DBusRequestNameReply? ownership;
    try {
      await client.registerObject(object);
      object.subscribe();
      ownership = await client.requestName(
        _busName,
        flags: const {DBusRequestNameFlag.doNotQueue},
      );
    } catch (_) {
      throw StateError('Could not publish Sone on D-Bus.');
    } finally {
      if (ownership != DBusRequestNameReply.primaryOwner) {
        try {
          await object.unsubscribe();
        } finally {
          await client.close();
        }
      }
    }

    if (ownership != DBusRequestNameReply.primaryOwner) {
      throw StateError('The Sone MPRIS bus name is already in use.');
    }
    return MprisService._(client, object);
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    try {
      await _object.unsubscribe();
      await _client.unregisterObject(_object);
      await _client.releaseName(_busName);
    } on DBusClosedException {
      // Disconnecting already releases the name.
    } finally {
      await _client.close();
    }
  }
}

final class _MprisObject extends DBusObject {
  _MprisObject(this._playback)
    : super(DBusObjectPath('/org/mpris/MediaPlayer2'));

  final PlaybackController _playback;
  StreamSubscription<PlaybackSnapshot>? _changes;
  StreamSubscription<Duration>? _seeks;

  static final _rootProperties = <String, DBusValue>{
    'Identity': const DBusString('Sone'),
    'CanRaise': const DBusBoolean(false),
    'CanQuit': const DBusBoolean(false),
    'HasTrackList': const DBusBoolean(false),
    'SupportedUriSchemes': DBusArray.string(const []),
    'SupportedMimeTypes': DBusArray.string(const []),
  };
  static const _fixedPlayerProperties = <String, DBusValue>{
    'CanControl': DBusBoolean(true),
    'Rate': DBusDouble(1.0),
    'MinimumRate': DBusDouble(1.0),
    'MaximumRate': DBusDouble(1.0),
  };
  static const _dynamicPlayerProperties = {
    'PlaybackStatus': 's',
    'LoopStatus': 's',
    'Shuffle': 'b',
    'Metadata': 'a{sv}',
    'Volume': 'd',
    'Position': 'x',
    'CanGoNext': 'b',
    'CanGoPrevious': 'b',
    'CanPlay': 'b',
    'CanPause': 'b',
    'CanSeek': 'b',
  };
  static const _writablePlayerProperties = {
    'LoopStatus',
    'Shuffle',
    'Volume',
    'Rate',
  };
  static final _rootMethods = {
    for (final name in ['Raise', 'Quit']) name: DBusIntrospectMethod(name),
  };
  static final _playerMethods = {
    for (final name in [
      'Next',
      'Previous',
      'Pause',
      'PlayPause',
      'Stop',
      'Play',
    ])
      name: DBusIntrospectMethod(name),
    'Seek': DBusIntrospectMethod('Seek', args: [_input('x', 'Offset')]),
    'SetPosition': DBusIntrospectMethod(
      'SetPosition',
      args: [_input('o', 'TrackId'), _input('x', 'Position')],
    ),
    'OpenUri': DBusIntrospectMethod('OpenUri', args: [_input('s', 'Uri')]),
  };

  static DBusIntrospectArgument _input(String type, String name) =>
      DBusIntrospectArgument(
        DBusSignature(type),
        DBusArgumentDirection.in_,
        name: name,
      );

  static DBusIntrospectProperty _property(String name, DBusSignature type) =>
      DBusIntrospectProperty(
        name,
        type,
        access: _writablePlayerProperties.contains(name)
            ? DBusPropertyAccess.readwrite
            : DBusPropertyAccess.read,
        annotations: [
          if (name == 'Position' || name == 'CanControl')
            DBusIntrospectAnnotation(
              'org.freedesktop.DBus.Property.EmitsChangedSignal',
              'false',
            ),
        ],
      );

  static final _interfaces = [
    DBusIntrospectInterface(
      _root,
      methods: _rootMethods.values.toList(),
      properties: [
        for (final entry in _rootProperties.entries)
          _property(entry.key, entry.value.signature),
      ],
    ),
    DBusIntrospectInterface(
      _player,
      methods: _playerMethods.values.toList(),
      signals: [
        DBusIntrospectSignal(
          'Seeked',
          args: [
            DBusIntrospectArgument(
              DBusSignature('x'),
              DBusArgumentDirection.out,
              name: 'Position',
            ),
          ],
        ),
      ],
      properties: [
        for (final entry in _fixedPlayerProperties.entries)
          _property(entry.key, entry.value.signature),
        for (final entry in _dynamicPlayerProperties.entries)
          _property(entry.key, DBusSignature(entry.value)),
      ],
    ),
  ];

  @override
  List<DBusIntrospectInterface> introspect() => _interfaces;

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async {
    final interface =
        call.interface ??
        (_rootMethods.containsKey(call.name) ? _root : _player);
    final methods = switch (interface) {
      _root => _rootMethods,
      _player => _playerMethods,
      _ => null,
    };
    if (methods == null) return DBusMethodErrorResponse.unknownInterface();
    final method = methods[call.name];
    if (method == null) return DBusMethodErrorResponse.unknownMethod();
    if (call.signature != method.inputSignature) {
      return DBusMethodErrorResponse.invalidArgs();
    }
    if (interface == _root || call.name == 'OpenUri') {
      return DBusMethodErrorResponse.notSupported();
    }

    final state = _playback.state;
    try {
      switch (call.name) {
        case 'Next':
          if (state.canNext) await _playback.next();
        case 'Previous':
          if (state.canPrevious) await _playback.previous();
        case 'Pause':
          if (state.canPause) await _playback.pause();
        case 'PlayPause':
          if (!state.canPause) return DBusMethodErrorResponse.notSupported();
          await _playback.toggle();
        case 'Stop':
          await _playback.stop();
        case 'Play':
          if (state.canPlay) await _playback.play();
        case 'Seek':
          if (state.canSeek) await _seek(state, call.values[0].asInt64());
        case 'SetPosition':
          final track = state.track;
          final position = call.values[1].asInt64();
          final length = state.duration.inMicroseconds;
          if (state.canSeek &&
              track != null &&
              call.values[0].asObjectPath() == _trackPath(track) &&
              position >= 0 &&
              (length <= 0 || position <= length)) {
            await _playback.seek(Duration(microseconds: position));
          }
      }
      return DBusMethodSuccessResponse();
    } catch (_) {
      return DBusMethodErrorResponse.failed('Playback command failed.');
    }
  }

  Future<void> _seek(PlaybackSnapshot state, int offset) async {
    final length = state.duration.inMicroseconds;
    // Compare before adding so a signed 64-bit offset cannot wrap.
    if (length > 0 && offset > length - state.position.inMicroseconds) {
      if (state.canNext) await _playback.next();
    } else {
      await _playback.seekBy(Duration(microseconds: offset));
    }
  }

  @override
  Future<DBusMethodResponse> getProperty(String interface, String name) async {
    final DBusValue? value;
    switch (interface) {
      case _root:
        value = _rootProperties[name];
      case _player:
        value =
            _fixedPlayerProperties[name] ??
            _dynamicProperty(name, _playback.state);
      default:
        return DBusMethodErrorResponse.unknownInterface();
    }
    return value == null
        ? DBusMethodErrorResponse.unknownProperty()
        : DBusGetPropertyResponse(value);
  }

  @override
  Future<DBusMethodResponse> getAllProperties(String interface) async {
    if (interface == _root) {
      return DBusGetAllPropertiesResponse(_rootProperties);
    }
    if (interface != _player) return DBusMethodErrorResponse.unknownInterface();
    final state = _playback.state;
    return DBusGetAllPropertiesResponse({
      ..._fixedPlayerProperties,
      for (final name in _dynamicPlayerProperties.keys)
        name: _dynamicProperty(name, state)!,
    });
  }

  @override
  Future<DBusMethodResponse> setProperty(
    String interface,
    String name,
    DBusValue value,
  ) async {
    final exists = switch (interface) {
      _root => _rootProperties.containsKey(name),
      _player =>
        _fixedPlayerProperties.containsKey(name) ||
            _dynamicPlayerProperties.containsKey(name),
      _ => null,
    };
    if (exists == null) return DBusMethodErrorResponse.unknownInterface();
    if (!exists) return DBusMethodErrorResponse.unknownProperty();
    if (!_writablePlayerProperties.contains(name)) {
      return DBusMethodErrorResponse.propertyReadOnly();
    }
    try {
      switch (name) {
        case 'LoopStatus':
          if (value is! DBusString) {
            return DBusMethodErrorResponse.invalidArgs();
          }
          final repeat = switch (value.value) {
            'None' => RepeatMode.off,
            'Playlist' => RepeatMode.all,
            'Track' => RepeatMode.one,
            _ => null,
          };
          if (repeat == null) return DBusMethodErrorResponse.invalidArgs();
          _playback.setRepeat(repeat);
        case 'Shuffle':
          if (value is! DBusBoolean) {
            return DBusMethodErrorResponse.invalidArgs();
          }
          _playback.setShuffle(value.value);
        case 'Volume' || 'Rate':
          if (value is! DBusDouble || !value.value.isFinite) {
            return DBusMethodErrorResponse.invalidArgs();
          }
          if (name == 'Volume') {
            await _playback.setVolume(value.value);
          } else if (value.value == 0.0 && _playback.state.canPause) {
            // Normal speed is fixed; MPRIS treats a zero rate as Pause.
            await _playback.pause();
          }
      }
      return DBusMethodSuccessResponse();
    } catch (_) {
      return DBusMethodErrorResponse.failed('Playback command failed.');
    }
  }

  static DBusValue? _dynamicProperty(String name, PlaybackSnapshot state) =>
      switch (name) {
        'PlaybackStatus' => _status(state.status),
        'LoopStatus' => _loopStatus(state.repeat),
        'Shuffle' => DBusBoolean(state.shuffle),
        'Metadata' => _metadata(state),
        'Volume' => DBusDouble(state.volume),
        'Position' => DBusInt64(state.position.inMicroseconds),
        'CanGoNext' => DBusBoolean(state.canNext),
        'CanGoPrevious' => DBusBoolean(state.canPrevious),
        'CanPlay' => DBusBoolean(state.canPlay),
        'CanPause' => DBusBoolean(state.canPause),
        'CanSeek' => DBusBoolean(state.canSeek),
        _ => null,
      };

  static DBusString _status(PlaybackStatus status) => switch (status) {
    PlaybackStatus.playing => const DBusString('Playing'),
    PlaybackStatus.paused => const DBusString('Paused'),
    PlaybackStatus.stopped => const DBusString('Stopped'),
  };

  static DBusString _loopStatus(RepeatMode repeat) => switch (repeat) {
    RepeatMode.off => const DBusString('None'),
    RepeatMode.all => const DBusString('Playlist'),
    RepeatMode.one => const DBusString('Track'),
  };

  static DBusObjectPath _trackPath(Track track) => DBusObjectPath(
    '/app/sone/track/${_idPart(track.chatId)}/${_idPart(track.messageId)}',
  );

  static String _idPart(int id) =>
      id < 0 ? 'n${id.toString().substring(1)}' : 'p$id';

  static final _emptyMetadata = DBusDict.stringVariant(const {});

  static DBusDict _metadata(PlaybackSnapshot state) {
    final track = state.track;
    if (track == null) return _emptyMetadata;
    return DBusDict.stringVariant({
      'mpris:trackid': _trackPath(track),
      if (state.duration > Duration.zero)
        'mpris:length': DBusInt64(state.duration.inMicroseconds),
      if (track.title.isNotEmpty) 'xesam:title': DBusString(_text(track.title)),
      if (track.artist.isNotEmpty)
        'xesam:artist': DBusArray.string([_text(track.artist)]),
      if (track.album.isNotEmpty) 'xesam:album': DBusString(_text(track.album)),
    });
  }

  // D-Bus strings must not contain embedded NULs.
  static String _text(String text) => text.replaceAll('\u0000', '\uFFFD');

  static bool _sameMetadata(PlaybackSnapshot before, PlaybackSnapshot after) {
    final a = before.track;
    final b = after.track;
    if (a == null || b == null) return a == b;
    return before.duration == after.duration &&
        (identical(a, b) ||
            (a.chatId == b.chatId &&
                a.messageId == b.messageId &&
                a.localPath == b.localPath &&
                a.title == b.title &&
                a.artist == b.artist &&
                a.album == b.album));
  }

  void subscribe() {
    // Retain the previous snapshot only to compute the outgoing D-Bus diff.
    var previous = _playback.state;
    _changes = _playback.changes.listen((state) {
      final before = previous;
      previous = state;
      Map<String, DBusValue>? changed;
      if (before.status != state.status) {
        (changed ??= {})['PlaybackStatus'] = _status(state.status);
      }
      if (before.repeat != state.repeat) {
        (changed ??= {})['LoopStatus'] = _loopStatus(state.repeat);
      }
      if (before.shuffle != state.shuffle) {
        (changed ??= {})['Shuffle'] = DBusBoolean(state.shuffle);
      }
      if (!_sameMetadata(before, state)) {
        (changed ??= {})['Metadata'] = _metadata(state);
      }
      if (before.volume != state.volume) {
        (changed ??= {})['Volume'] = DBusDouble(state.volume);
      }
      if (before.canNext != state.canNext) {
        (changed ??= {})['CanGoNext'] = DBusBoolean(state.canNext);
      }
      if (before.canPrevious != state.canPrevious) {
        (changed ??= {})['CanGoPrevious'] = DBusBoolean(state.canPrevious);
      }
      if (before.canPlay != state.canPlay) {
        (changed ??= {})['CanPlay'] = DBusBoolean(state.canPlay);
      }
      if (before.canPause != state.canPause) {
        (changed ??= {})['CanPause'] = DBusBoolean(state.canPause);
      }
      if (before.canSeek != state.canSeek) {
        (changed ??= {})['CanSeek'] = DBusBoolean(state.canSeek);
      }
      if (changed != null) {
        unawaited(
          _publish(emitPropertiesChanged(_player, changedProperties: changed)),
        );
      }
    });
    _seeks = _playback.seeked.listen((position) {
      unawaited(
        _publish(
          emitSignal(_player, 'Seeked', [DBusInt64(position.inMicroseconds)]),
        ),
      );
    });
  }

  Future<void> unsubscribe() async {
    await _changes?.cancel();
    await _seeks?.cancel();
  }

  Future<void> _publish(Future<void> signal) async {
    try {
      await signal;
    } on DBusClosedException {
      // A signal can race with a bus disconnect or a service shutdown.
    }
  }
}
