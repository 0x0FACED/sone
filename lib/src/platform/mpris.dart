import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dbus/dbus.dart';

import '../library.dart';
import '../local/audio_metadata.dart';
import '../playback.dart';
import '../playback_rate.dart';

const _busName = 'org.mpris.MediaPlayer2.sone';
const _root = 'org.mpris.MediaPlayer2';
const _player = 'org.mpris.MediaPlayer2.Player';
const _desktopEntry = 'dev.sone.sone';

typedef MprisArtworkResolver = Future<Uint8List?> Function(Track track);

final class MprisService {
  MprisService._(this._client, this._object);

  final DBusClient _client;
  final _MprisObject _object;
  Future<void>? _closing;

  /// Publishes Sone on the session bus unless a private bus is provided.
  static Future<MprisService> start(
    PlaybackController playback, {
    DBusAddress? address,
    Future<void> Function()? onRaise,
    MprisArtworkResolver? resolveArtwork,
  }) async {
    final DBusClient client;
    try {
      client = address == null ? DBusClient.session() : DBusClient(address);
    } catch (_) {
      throw StateError('Could not open the D-Bus session bus.');
    }
    final object = _MprisObject(
      playback,
      onRaise: onRaise,
      resolveArtwork: resolveArtwork,
    );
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

  /// Re-resolves artwork for the currently active track and notifies D-Bus if it changed.
  void refreshArtwork() => _object.refreshArtwork();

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
  _MprisObject(
    this._playback, {
    Future<void> Function()? onRaise,
    MprisArtworkResolver? resolveArtwork,
  }) : _onRaise = onRaise,
       _resolveArtwork = resolveArtwork,
       super(DBusObjectPath('/org/mpris/MediaPlayer2'));

  final PlaybackController _playback;
  final Future<void> Function()? _onRaise;
  final MprisArtworkResolver? _resolveArtwork;
  StreamSubscription<PlaybackSnapshot>? _changes;
  StreamSubscription<Duration>? _seeks;
  Track? _artTrack;
  String? _artUrl;
  File? _artFile;
  int _artGeneration = 0;

  late final _rootProperties = <String, DBusValue>{
    'Identity': const DBusString('Sone'),
    'DesktopEntry': const DBusString(_desktopEntry),
    'CanRaise': DBusBoolean(_onRaise != null),
    'CanQuit': const DBusBoolean(false),
    'HasTrackList': const DBusBoolean(false),
    'SupportedUriSchemes': DBusArray.string(const []),
    'SupportedMimeTypes': DBusArray.string(const []),
  };
  static const _fixedPlayerProperties = <String, DBusValue>{
    'CanControl': DBusBoolean(true),
    'MinimumRate': DBusDouble(minPlaybackRate),
    'MaximumRate': DBusDouble(maxPlaybackRate),
  };
  static const _dynamicPlayerProperties = {
    'PlaybackStatus': 's',
    'LoopStatus': 's',
    'Shuffle': 'b',
    'Metadata': 'a{sv}',
    'Volume': 'd',
    'Rate': 'd',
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

  static const _rootPropertyTypes = <String, String>{
    'Identity': 's',
    'DesktopEntry': 's',
    'CanRaise': 'b',
    'CanQuit': 'b',
    'HasTrackList': 'b',
    'SupportedUriSchemes': 'as',
    'SupportedMimeTypes': 'as',
  };
  static final _interfaces = [
    DBusIntrospectInterface(
      _root,
      methods: _rootMethods.values.toList(),
      properties: [
        for (final entry in _rootPropertyTypes.entries)
          _property(entry.key, DBusSignature(entry.value)),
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
    if (interface == _root) {
      if (call.name == 'Raise' && _onRaise != null) {
        try {
          await _onRaise();
          return DBusMethodSuccessResponse();
        } catch (_) {
          return DBusMethodErrorResponse.failed('Could not raise Sone.');
        }
      }
      return DBusMethodErrorResponse.notSupported();
    }
    if (call.name == 'OpenUri') {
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
        case 'Volume':
          if (value is! DBusDouble || !value.value.isFinite) {
            return DBusMethodErrorResponse.invalidArgs();
          }
          await _playback.setVolume(value.value);
        case 'Rate':
          if (value is! DBusDouble || !value.value.isFinite) {
            return DBusMethodErrorResponse.invalidArgs();
          }
          if (value.value == 0.0) {
            // MPRIS treats a zero rate as Pause.
            if (_playback.state.canPause) await _playback.pause();
          } else if (value.value < minPlaybackRate ||
              value.value > maxPlaybackRate) {
            return DBusMethodErrorResponse.invalidArgs();
          } else {
            await _playback.setPlaybackRate(value.value);
          }
      }
      return DBusMethodSuccessResponse();
    } catch (_) {
      return DBusMethodErrorResponse.failed('Playback command failed.');
    }
  }

  DBusValue? _dynamicProperty(String name, PlaybackSnapshot state) =>
      switch (name) {
        'PlaybackStatus' => _status(state.status),
        'LoopStatus' => _loopStatus(state.repeat),
        'Shuffle' => DBusBoolean(state.shuffle),
        'Metadata' => _metadata(state, artUrl: _artUrlFor(state.track)),
        'Volume' => DBusDouble(state.volume),
        'Rate' => DBusDouble(state.playbackRate),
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

  String? _artUrlFor(Track? track) {
    if (track == null || _artTrack == null) return null;
    return _sameTrackIdentity(_artTrack!, track) ? _artUrl : null;
  }

  static bool _sameTrackIdentity(Track a, Track b) =>
      a.chatId == b.chatId &&
      a.messageId == b.messageId &&
      a.localPath == b.localPath;

  static DBusDict _metadata(PlaybackSnapshot state, {String? artUrl}) {
    final track = state.track;
    if (track == null) return _emptyMetadata;
    final artists = track.effectiveArtists
        .map((artist) => artist.trim())
        .where((artist) => artist.isNotEmpty)
        .map(_text)
        .toList(growable: false);
    final artistList = artists.isNotEmpty
        ? artists
        : (track.artist.isNotEmpty ? [_text(track.artist)] : const <String>[]);
    return DBusDict.stringVariant({
      'mpris:trackid': _trackPath(track),
      if (state.duration > Duration.zero)
        'mpris:length': DBusInt64(state.duration.inMicroseconds),
      if (track.title.isNotEmpty) 'xesam:title': DBusString(_text(track.title)),
      if (artistList.isNotEmpty) 'xesam:artist': DBusArray.string(artistList),
      if (track.album.isNotEmpty) 'xesam:album': DBusString(_text(track.album)),
      if (artUrl != null && artUrl.isNotEmpty)
        'mpris:artUrl': DBusString(artUrl),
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
            (_sameTrackIdentity(a, b) &&
                a.title == b.title &&
                a.artist == b.artist &&
                a.albumArtist == b.albumArtist &&
                _sameStringList(a.artists, b.artists) &&
                a.album == b.album));
  }

  static bool _sameStringList(List<String> a, List<String> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  void refreshArtwork() {
    final track = _playback.state.track;
    if (track == null) return;
    _artTrack = track;
    final hadArt = _artUrl != null;
    _artUrl = null;
    final generation = ++_artGeneration;
    if (hadArt) {
      unawaited(
        _publish(
          emitPropertiesChanged(
            _player,
            changedProperties: {
              'Metadata': _metadata(_playback.state, artUrl: null),
            },
          ),
        ),
      );
    }
    unawaited(_resolveAndPublishArtwork(track, generation));
  }

  void _syncArtworkFor(Track? track) {
    if (track == null) {
      _artGeneration++;
      _artTrack = null;
      _artUrl = null;
      _deleteArtFile();
      return;
    }
    final previous = _artTrack;
    if (previous != null && _sameTrackIdentity(previous, track)) return;
    _artTrack = track;
    _artUrl = null;
    _deleteArtFile();
    final generation = ++_artGeneration;
    unawaited(_resolveAndPublishArtwork(track, generation));
  }

  Future<void> _resolveAndPublishArtwork(Track track, int generation) async {
    try {
      final path = track.localPath;
      Uint8List? bytes;
      if (_resolveArtwork != null) {
        bytes = await _resolveArtwork(track);
      } else if (path != null) {
        bytes = await Isolate.run(() => readAudioArtwork(path));
      }
      if (generation != _artGeneration) return;
      final current = _playback.state.track;
      if (current == null || !_sameTrackIdentity(current, track)) return;
      if (bytes == null || bytes.isEmpty) return;

      final ext = _artworkExtension(bytes);
      final file = File(
        '${Directory.systemTemp.path}/sone_mpris_art_${pid}_$generation$ext',
      );
      await file.writeAsBytes(bytes, flush: true);
      if (generation != _artGeneration) {
        unawaited(_deleteFile(file));
        return;
      }
      final previousFile = _artFile;
      _artFile = file;
      if (previousFile != null && previousFile.path != file.path) {
        unawaited(_deleteFile(previousFile));
      }
      final uri = Uri.file(file.path).toString();
      if (_artUrl == uri) return;
      _artUrl = uri;
      final latestState = _playback.state;
      final latestTrack = latestState.track;
      if (latestTrack == null || !_sameTrackIdentity(latestTrack, track)) {
        return;
      }
      await _publish(
        emitPropertiesChanged(
          _player,
          changedProperties: {'Metadata': _metadata(latestState, artUrl: uri)},
        ),
      );
    } catch (_) {
      // Missing or unreadable artwork never blocks MPRIS state updates.
    }
  }

  void _deleteArtFile() {
    final file = _artFile;
    if (file == null) return;
    _artFile = null;
    unawaited(_deleteFile(file));
  }

  static Future<void> _deleteFile(File file) async {
    try {
      await file.delete();
    } on FileSystemException {
      // Ignore already removed temp artwork.
    }
  }

  static String _artworkExtension(Uint8List bytes) {
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return '.png';
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return '.jpg';
    }
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return '.webp';
    }
    if (bytes.length >= 6 &&
        bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46) {
      return '.gif';
    }
    return '.img';
  }

  void subscribe() {
    // Retain the previous snapshot only to compute the outgoing D-Bus diff.
    var previous = _playback.state;
    _syncArtworkFor(previous.track);
    _changes = _playback.changes.listen((state) {
      final before = previous;
      previous = state;
      final trackChanged =
          (before.track == null) != (state.track == null) ||
          (before.track != null &&
              state.track != null &&
              !_sameTrackIdentity(before.track!, state.track!));
      if (trackChanged) {
        _syncArtworkFor(state.track);
      }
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
        (changed ??= {})['Metadata'] = _metadata(
          state,
          artUrl: _artUrlFor(state.track),
        );
      }
      if (before.volume != state.volume) {
        (changed ??= {})['Volume'] = DBusDouble(state.volume);
      }
      if (before.playbackRate != state.playbackRate) {
        (changed ??= {})['Rate'] = DBusDouble(state.playbackRate);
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
    _artGeneration++;
    _deleteArtFile();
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
