import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../playback.dart';

/// Watches the audio server's route for this process, never its default sink.
final class LinuxAudioRouteMonitor {
  LinuxAudioRouteMonitor._(
    this._playback,
    this._onDucking,
    this._pactl,
    this._pwDump,
  );

  /// Set libmpv's audio-client-name before opening the first track.
  static const clientName = 'Sone';

  static LinuxAudioRouteMonitor start(
    PlaybackController playback, {
    required void Function(bool) onDucking,
    String pactl = 'pactl',
    String pwDump = 'pw-dump',
  }) {
    final monitor = LinuxAudioRouteMonitor._(
      playback,
      onDucking,
      pactl,
      pwDump,
    );
    if (Platform.isLinux) {
      monitor._status = playback.state.status;
      monitor._playbackChanges = playback.changes.listen(monitor._onPlayback);
      monitor._watching = monitor._watch();
    }
    return monitor;
  }

  static const _settle = Duration(milliseconds: 35);
  static final _pulseEvent = RegExp(r' on (sink-input|sink|card) #\d+$');

  final PlaybackController _playback;
  final void Function(bool) _onDucking;
  final String _pactl;
  final String _pwDump;
  final _children = <Process>{};
  StreamSubscription<PlaybackSnapshot>? _playbackChanges;
  Future<void>? _watching;
  Future<void>? _pulseRead;
  Future<void>? _closing;
  Timer? _timer;
  _Sink? _route;
  PlaybackStatus? _status;
  var _epoch = 0;
  var _closed = false;
  var _pulseReady = false;
  var _pulseDirty = false;
  _PipeWireGraph? _pipeWire;

  bool get _playing =>
      !_closed && _playback.state.status == PlaybackStatus.playing;

  void _onPlayback(PlaybackSnapshot state) {
    if (_status == state.status) return;
    _status = state.status;
    ++_epoch;
    _route = null;
    if (_playing) _schedule();
  }

  Future<void> _watch() async {
    await _watchPulse();
    if (_closed) return;
    _route = null;
    _onDucking(false);
    await _watchPipeWire();
  }

  Future<Process?> _spawn(String command, List<String> arguments) async {
    if (_closed) return null;
    try {
      final child = await Process.start(
        command,
        arguments,
        // pactl uses libpulse's normal server selection, but an optional
        // observer must never auto-start a PulseAudio daemon.
        environment: const {'LC_ALL': 'C', 'PULSE_BINARY': '/dev/null'},
      );
      unawaited(child.stderr.drain<void>());
      if (_closed) {
        child.kill();
        unawaited(child.stdout.drain<void>());
        await child.exitCode;
        return null;
      }
      _children.add(child);
      unawaited(child.exitCode.then<void>((_) => _children.remove(child)));
      return child;
    } on ProcessException {
      return null;
    }
  }

  Future<void> _watchPulse() async {
    final child = await _spawn(_pactl, const ['subscribe']);
    if (child == null) return;
    final events = _lines(child).listen((line) {
      if (_pulseEvent.hasMatch(line)) _schedule();
    });
    try {
      // PulseAudio JSON introspection also reports native PipeWire streams on
      // pipewire-pulse, including their graph-derived sink and owning client.
      _pulseReady = await _readPulse();
      if (_pulseReady) {
        if (_playing) _schedule();
        await child.exitCode;
      }
    } finally {
      _pulseReady = false;
      _timer?.cancel();
      _timer = null;
      child.kill();
      await events.cancel();
      await child.exitCode;
      await _pulseRead;
    }
  }

  Future<String?> _capture(String command, List<String> arguments) async {
    final child = await _spawn(command, arguments);
    if (child == null) return null;
    try {
      final (output, code) = await (
        child.stdout.transform(const Utf8Decoder(allowMalformed: true)).join(),
        child.exitCode,
      ).wait.timeout(const Duration(seconds: 2));
      return code == 0 ? output : null;
    } on TimeoutException {
      child.kill();
      return null;
    }
  }

  Future<bool> _readPulse() async {
    final epoch = _epoch;
    final output = await _capture(_pactl, const ['-f', 'json', 'list']);
    if (output == null) return false;
    try {
      final snapshot = _pulseSnapshot(jsonDecode(output));
      if (snapshot == null) return false;
      if (!_closed && epoch == _epoch) _observe(snapshot);
      return true;
    } on FormatException {
      return false;
    }
  }

  Future<void> _refreshPulse() async {
    if (!await _readPulse()) {
      _route = null;
      _onDucking(false);
    }
    _pulseRead = null;
    if (_pulseDirty) {
      _pulseDirty = false;
      _schedule();
    }
  }

  Future<void> _watchPipeWire() async {
    // Older pw-dump versions omit removals, leaving stale links in the graph.
    final output = await _capture(_pwDump, const ['--version']);
    if (output == null || !_hasRemovalEvents(output)) return;
    final child = await _spawn(_pwDump, const ['-m', '-N']);
    if (child == null) return;
    final graph = _pipeWire = _PipeWireGraph();
    // pw-dump --monitor emits a sequence of pretty-printed JSON arrays: a
    // full initial graph and then changed or removed objects only.
    StringBuffer? document;
    try {
      await for (final line in _lines(child)) {
        if (line == '[') document = StringBuffer();
        document?.writeln(line);
        if (line != ']' || document == null) continue;
        if (graph.update(jsonDecode(document.toString()))) _schedule();
        document = null;
      }
    } on FormatException {
      // No trustworthy graph from this version of the tool.
    } finally {
      _pipeWire = null;
      _timer?.cancel();
      _timer = null;
      _route = null;
      _onDucking(false);
      child.kill();
      await child.exitCode;
    }
  }

  static bool _hasRemovalEvents(String output) {
    final version = RegExp(
      r'Compiled with libpipewire (\d+)\.(\d+)\.(\d+)',
    ).firstMatch(output);
    if (version == null) return false;
    final major = int.parse(version[1]!);
    final minor = int.parse(version[2]!);
    final patch = int.parse(version[3]!);
    return major > 0 || minor > 3 || (minor == 3 && patch >= 52);
  }

  static Stream<String> _lines(Process child) => child.stdout
      .transform(const Utf8Decoder(allowMalformed: true))
      .transform(const LineSplitter());

  void _schedule() {
    if (!_playing || (!_pulseReady && _pipeWire == null)) return;
    if (_pulseRead != null) {
      _pulseDirty = true;
      return;
    }
    // Links, card ports, and sinks can change in one hardware event.
    _timer ??= Timer(_settle, () {
      _timer = null;
      if (!_playing) return;
      final graph = _pipeWire;
      if (graph != null) {
        _observe(graph.snapshot());
      } else if (_pulseReady) {
        _pulseRead = _refreshPulse();
      }
    });
  }

  void _observe(_Snapshot snapshot) {
    if (!_playing) return;
    final previous = _route;
    if (previous != null && snapshot.lost(previous)) {
      _route = null;
      _onDucking(false);
      unawaited(_pause());
      return;
    }
    final next = snapshot.sinks[snapshot.routedSink];
    _route = next != null && !snapshot.portUnavailable(next) ? next : null;
    _onDucking(_route != null && snapshot.duck);
  }

  Future<void> _pause() async {
    try {
      await _playback.pause();
    } on PlaybackException {
      // The controller reports its own transport error.
    }
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    _onDucking(false);
    _timer?.cancel();
    for (final child in _children) {
      child.kill();
    }
    await _playbackChanges?.cancel();
    await _watching;
  }
}

// A disappearance is checked against the previous *actual* sink and port,
// even if the server already moved Sone to a fallback or switched active_port.
// A plain move between healthy outputs never counts as a loss.
final class _Snapshot {
  const _Snapshot(this.routedSink, this.sinks, this.cardPorts, this.duck);

  final int? routedSink;
  final bool duck;
  final Map<int, _Sink> sinks;
  final Map<String, Map<String, bool>> cardPorts;

  bool portUnavailable(_Sink old) =>
      old.port != null &&
      (sinks[old.id]?.ports[old.port] == false ||
          cardPorts[old.card]?[old.port] == false);

  bool lost(_Sink old) =>
      sinks[old.id]?.name != old.name || portUnavailable(old);
}

typedef _Sink = ({
  int id,
  String name,
  String? card,
  String? port,
  Map<String, bool> ports,
});

typedef _Json = Map<String, Object?>;

_Json _object(Object? value) => value is _Json ? value : const {};
Iterable<_Json> _objects(Object? value) =>
    value is List ? value.whereType<_Json>() : const [];
String? _text(Object? value) => value is String ? value : null;
int? _id(Object? value) => switch (value) {
  int number => number,
  String text => int.tryParse(text),
  _ => null,
};

void _setAvailability(Map<String, bool> ports, Object? name, Object? value) {
  if (name is! String) return;
  switch (value) {
    case 'available' || 'yes':
      ports[name] = true;
    case 'not available' || 'no':
      ports[name] = false;
  }
}

bool _owns(_Json stream, _Json client) =>
    stream['application.name'] == LinuxAudioRouteMonitor.clientName &&
    (_id(stream['application.process.id']) ??
            _id(client['application.process.id']) ??
            _id(client['pipewire.sec.pid'])) ==
        pid;

// Telegram Desktop can use the same unlabelled OpenAL stream for voice
// messages and other media. Never infer activity from an idle client alone.
bool _interruptsMusic(_Json props, _Json client) {
  String? field(String key) => _text(props[key] ?? client[key])?.toLowerCase();
  switch (field('media.role')) {
    case 'event' || 'notification' || 'phone' || 'communication':
      return true;
  }
  final name = field('application.name');
  final binary = field('application.process.binary');
  return name == 'telegram' ||
      name == 'telegram desktop' ||
      field('application.id') == 'org.telegram.desktop' ||
      binary == 'telegram-desktop' ||
      binary == 'telegram';
}

_Snapshot? _pulseSnapshot(Object? json) {
  final root = _object(json);
  if (root['sinks'] is! List ||
      root['sink_inputs'] is! List ||
      root['clients'] is! List) {
    return null;
  }
  final clients = <int, _Json>{};
  for (final client in _objects(root['clients'])) {
    final index = _id(client['index']);
    if (index != null) clients[index] = _object(client['properties']);
  }
  int? routedSink;
  var foundInput = false;
  final interruptions = <int>{};
  for (final input in _objects(root['sink_inputs'])) {
    final props = _object(input['properties']);
    final client = clients[_id(input['client'])] ?? const <String, Object?>{};
    final sink = _id(input['sink']);
    if (!_owns(props, client)) {
      if (sink != null &&
          input['corked'] == false &&
          input['mute'] != true &&
          _interruptsMusic(props, client)) {
        interruptions.add(sink);
      }
      continue;
    }
    if (!foundInput) {
      foundInput = true;
      routedSink = sink;
    } else if (routedSink != sink) {
      routedSink = null;
      break;
    }
  }
  final cards = <String, Map<String, bool>>{};
  for (final card in _objects(root['cards'])) {
    final name = _text(card['name']);
    if (name == null) continue;
    final ports = cards[name] = {};
    for (final port in _object(card['ports']).entries) {
      _setAvailability(ports, port.key, _object(port.value)['availability']);
    }
  }
  final sinks = <int, _Sink>{};
  for (final sink in _objects(root['sinks'])) {
    final id = _id(sink['index']);
    final name = _text(sink['name']);
    if (id == null || name == null) continue;
    final ports = <String, bool>{};
    for (final port in _objects(sink['ports'])) {
      _setAvailability(ports, port['name'], port['availability']);
    }
    sinks[id] = (
      id: id,
      name: name,
      card: _text(_object(sink['properties'])['device.name']),
      port: _text(sink['active_port']),
      ports: ports,
    );
  }
  return _Snapshot(
    routedSink,
    sinks,
    cards,
    interruptions.contains(routedSink),
  );
}

final class _PipeWireGraph {
  static const _node = 'PipeWire:Interface:Node';
  static const _client = 'PipeWire:Interface:Client';
  static const _device = 'PipeWire:Interface:Device';
  static const _link = 'PipeWire:Interface:Link';

  // Keep only route-relevant objects and fields from monitor updates.
  final _nodes = <int, _Json>{};
  final _running = <int>{};
  final _muted = <int>{};
  final _clients = <int, _Json>{};
  final _devices = <int, _Json>{};
  final _links = <int, (int, int)>{};

  bool update(Object? document) {
    var changed = false;
    for (final object in _objects(document)) {
      final id = _id(object['id']);
      if (id == null) continue;
      final info = _object(object['info']);
      final props = _object(info['props']);
      switch (object['type']) {
        case _node:
          final kind = props['media.class'];
          if (kind == 'Audio/Sink' || kind == 'Stream/Output/Audio') {
            _nodes[id] = props;
            if (info['state'] == 'running') {
              _running.add(id);
            } else {
              _running.remove(id);
            }
            for (final param in _objects(_object(info['params'])['Props'])) {
              if (param['mute'] == true) {
                _muted.add(id);
              } else if (param['mute'] == false) {
                _muted.remove(id);
              }
            }
            changed = true;
          }
        case _client:
          _clients[id] = props;
          changed = true;
        case _device:
          if (props['media.class'] == 'Audio/Device') {
            _devices[id] = _object(info['params']);
            changed = true;
          }
        case _link:
          final from = _id(info['output-node-id']);
          final to = _id(info['input-node-id']);
          if (from != null && to != null) {
            _links[id] = (from, to);
            changed = true;
          }
        case null when object['info'] == null:
          changed = (_nodes.remove(id) != null) || changed;
          _running.remove(id);
          _muted.remove(id);
          changed = (_clients.remove(id) != null) || changed;
          changed = (_devices.remove(id) != null) || changed;
          changed = (_links.remove(id) != null) || changed;
      }
    }
    return changed;
  }

  _Snapshot snapshot() {
    final cards = <String, Map<String, bool>>{};
    final sinks = <int, _Sink>{};
    final streams = <int>{};
    final interruptions = <int>{};
    for (final MapEntry(key: id, value: props) in _nodes.entries) {
      if (props['media.class'] == 'Stream/Output/Audio') {
        final client =
            _clients[_id(props['client.id'])] ?? const <String, Object?>{};
        if (_owns(props, client)) {
          streams.add(id);
        } else if (_running.contains(id) &&
            !_muted.contains(id) &&
            _interruptsMusic(props, client)) {
          interruptions.add(id);
        }
        continue;
      }
      final name = _text(props['node.name']);
      if (name == null) continue;
      final card = _id(props['device.id']);
      final device = _devices[card] ?? const {};
      final profileDevice = _id(props['card.profile.device']);
      final ports = <String, bool>{};
      String? activePort;
      if (profileDevice != null) {
        for (final route in _objects(device['Route'])) {
          if (route['direction'] == 'Output' &&
              _id(route['device']) == profileDevice) {
            activePort = _text(route['name']);
            _setAvailability(ports, activePort, route['available']);
            break;
          }
        }
      }
      sinks[id] = (
        id: id,
        name: name,
        card: card?.toString(),
        port: activePort,
        ports: ports,
      );
    }
    for (final MapEntry(key: id, value: params) in _devices.entries) {
      final ports = cards['$id'] = {};
      for (final route in _objects(params['EnumRoute'])) {
        if (route['direction'] != 'Output') continue;
        _setAvailability(ports, route['name'], route['available']);
      }
    }
    int? sink;
    if (streams.isNotEmpty) {
      for (final (from, to) in _links.values) {
        if (!streams.contains(from) || !sinks.containsKey(to)) continue;
        if (sink != null && to != sink) {
          sink = null;
          break;
        }
        sink = to;
      }
    }
    final duck =
        sink != null &&
        interruptions.isNotEmpty &&
        _links.values.any(
          (link) => link.$2 == sink && interruptions.contains(link.$1),
        );
    return _Snapshot(sink, sinks, cards, duck);
  }
}
