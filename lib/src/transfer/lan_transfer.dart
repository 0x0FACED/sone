import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

const _codePrefixV1 = 'sone-transfer:1:';
const _codePrefixV2 = 'sone-transfer:2:';
const _maxEndpoints = 8;
const _maxPendingPeers = 4;
const _pairingTimeout = Duration(minutes: 2);
const _connectTimeout = Duration(seconds: 2);
const _handshakeTimeout = Duration(seconds: 4);
const _idleTimeout = Duration(seconds: 30);
const _commitTimeout = Duration(minutes: 5);

const _helloMagic = [0x53, 0x4f, 0x4e, 0x45]; // SONE
const _keyBytes = 32;
const _proofBytes = 32;
const _challengeBytes = 32;
const _clientProof = [1];
const _serverProof = [2];
final _random = Random.secure();
final _hmac = Hmac.sha256();
final _hkdf = Hkdf(hmac: _hmac, outputLength: 3 * _keyBytes);
final _sessionLabel = ascii.encode('sone-transfer/v1 session');

const _ready = 1;
const _data = 2;
const _end = 3;
const _ack = 4;
const _progress = 5;
const _headEnd = 6;
const _needEnd = 7;
const _headerBytes = 5;
const _tagBytes = 16;
const _maxChunk = 64 * 1024;
const _maxExchangeControlBytes = 16 * 1024 * 1024;
final _cipher = Chacha20.poly1305Aead();

const _invalidCode = _Failure('Invalid LAN transfer code.');
const _unavailable = _Failure('Could not start LAN pairing.');
const _noAddress = _Failure('No private IPv4 address is available.');
const _unreachable = _Failure('Could not connect to the LAN receiver.');
const _expired = _Failure('LAN transfer pairing expired.');
const _cancelled = _Failure('LAN transfer cancelled.');
const _idle = _Failure('LAN transfer timed out.');
const _interrupted = _Failure('LAN transfer was interrupted or invalid.');
const _notCommitted = _Failure('LAN transfer was not committed.');

typedef _Receive =
    Future<void> Function(Stream<List<int>> data, bool Function() isCancelled);

typedef LanExchangeRequestBlobs =
    Future<Stream<List<int>>> Function(
      Future<List<int>> Function() buildRequest,
    );

typedef LanExchangeReceive =
    Future<void> Function(
      Stream<List<int>> head,
      LanExchangeRequestBlobs requestBlobs,
      bool Function() isCancelled,
    );

/// One receiver, one authenticated sender. The QR code is a temporary secret.
final class LanReceiver {
  LanReceiver._(
    this._listener,
    this._secret,
    this._version,
    this._receive,
    this._receiveExchange,
    this._loopbackOnly,
    this.code,
  ) {
    // Pairing can fail before the caller starts awaiting done.
    _done.future.ignore();
    _expiry = Timer(_pairingTimeout, () => _finish(_expired));
    _listener.listen(
      _accept,
      onError: (Object _) => _finish(_unavailable),
      onDone: () {
        if (_listening) _finish(_unavailable);
      },
    );
  }

  /// Starts listening for a single-stream transfer (`sone-transfer:1:`).
  /// [receive] must consume the entire stream and return only after committing
  /// it; otherwise no success acknowledgement is sent.
  static Future<LanReceiver> open({
    required Future<void> Function(Stream<List<int>>, bool Function()) receive,
    bool loopbackOnly = false,
  }) => _open(version: 1, receive: receive, loopbackOnly: loopbackOnly);

  /// Starts listening for a two-phase delta transfer (`sone-transfer:2:`).
  /// The callback reads [head], computes the missing-item request inside
  /// [requestBlobs], consumes the returned blob stream, and commits before
  /// returning so `_ack` is sent only after publication.
  static Future<LanReceiver> openExchange({
    required LanExchangeReceive receive,
    bool loopbackOnly = false,
  }) => _open(version: 2, receiveExchange: receive, loopbackOnly: loopbackOnly);

  static Future<LanReceiver> _open({
    required int version,
    _Receive? receive,
    LanExchangeReceive? receiveExchange,
    required bool loopbackOnly,
  }) async {
    final List<InternetAddress> addresses;
    try {
      addresses = loopbackOnly
          ? [InternetAddress.loopbackIPv4]
          : await _localAddresses();
    } catch (_) {
      throw _unavailable;
    }
    if (addresses.isEmpty) throw _noAddress;

    final secret = SecretKeyData.random(length: _keyBytes);
    ServerSocket? listener;
    try {
      listener = await ServerSocket.bind(
        loopbackOnly ? InternetAddress.loopbackIPv4 : InternetAddress.anyIPv4,
        0,
        backlog: _maxPendingPeers,
      );
      final endpoints = addresses.map((address) => address.address).join(',');
      final token = base64Url.encode(secret.bytes).substring(0, 43);
      final prefix = version == 2 ? _codePrefixV2 : _codePrefixV1;
      return LanReceiver._(
        listener,
        secret,
        version,
        receive,
        receiveExchange,
        loopbackOnly,
        '$prefix${listener.port}:$endpoints:$token',
      );
    } catch (_) {
      secret.destroy();
      if (listener != null) {
        try {
          await listener.close();
        } catch (_) {
          // Do not surface platform connection details.
        }
      }
      throw _unavailable;
    }
  }

  final String code;
  final ServerSocket _listener;
  final SecretKeyData _secret;
  final int _version;
  final _Receive? _receive;
  final LanExchangeReceive? _receiveExchange;
  final bool _loopbackOnly;
  final _done = Completer<void>();
  final _pending = <_Channel, InternetAddress>{};
  late final Timer _expiry;
  bool _listening = true;
  Future<void>? _listenerClosed;
  _Channel? _active;

  /// Completes after commit and acknowledgement, or fails after cancellation,
  /// expiry, or an interrupted authenticated transfer.
  Future<void> get done => _done.future;

  Future<void> close() async {
    _finish(_cancelled);
    await _stopListening();
  }

  void _accept(Socket socket) {
    if (!_listening || _pending.length >= _maxPendingPeers) {
      socket.destroy();
      return;
    }
    try {
      final remote = socket.remoteAddress;
      var fromSameAddress = 0;
      for (final address in _pending.values) {
        if (address == remote) fromSameAddress++;
      }
      if (fromSameAddress >= 2 ||
          !_isLanAddress(remote, allowLoopback: _loopbackOnly)) {
        socket.destroy();
        return;
      }
      final channel = _Channel(socket);
      _pending[channel] = remote;
      unawaited(_serve(channel));
    } on SocketException {
      // The peer can reset the connection before its address is queried.
      socket.destroy();
    }
  }

  Future<void> _serve(_Channel channel) async {
    _Keys? keys;
    try {
      final hello = await channel.read(
        _helloMagic.length + 1 + _challengeBytes,
      );
      for (var i = 0; i < _helloMagic.length; i++) {
        if (hello[i] != _helloMagic[i]) return;
      }
      if (hello[_helloMagic.length] != _version) return;
      final clientChallenge = Uint8List.sublistView(
        hello,
        _helloMagic.length + 1,
      );
      final serverChallenge = _newChallenge();
      keys = await _Keys.derive(_secret, clientChallenge, serverChallenge);
      final proof = await keys.makeProof(_serverProof);
      await channel.write(serverChallenge, proof.bytes);
      await keys.verifyProof(_clientProof, await channel.read(_proofBytes));
      keys.proof.destroy();
      channel.checkOpen();
      if (!_listening) return;

      // Claim synchronously: no other peer can reach the callback.
      _pending.remove(channel);
      _active = channel;
      await _stopListening();
      channel.startTransfer();
      final outgoing = _Frames(channel, keys.toSender);
      final incoming = _Frames(channel, keys.toReceiver);
      await outgoing.write(_ready);

      var ended = false;
      var received = false;
      Future<void> watchDisconnect() async {
        try {
          // Once the sender finishes its payload it sends no further bytes.
          // EOF or extra bytes before publication both invalidate the stream.
          await channel.read(1);
        } catch (_) {
          // An EOF or socket error also means the sender stopped waiting.
        }
        if (!received) channel.close(_interrupted);
      }

      void markEnded() {
        channel.waitForCommit();
        ended = true;
        unawaited(watchDisconnect());
      }

      Future<void> runCallback() {
        final receive = _receive;
        if (receive != null) {
          return receive(
            incoming.readStream(endType: _end, onEnd: markEnded),
            () => channel.failure != null,
          );
        }
        var requested = false;
        var headEnded = false;
        final head = incoming.readStream(
          endType: _headEnd,
          onEnd: () => headEnded = true,
        );
        Future<Stream<List<int>>> requestBlobs(
          Future<List<int>> Function() buildRequest,
        ) async {
          if (requested || !headEnded) throw _interrupted;
          requested = true;
          final requestFuture = buildRequest();
          final ready = requestFuture.then(
            (_) => true,
            onError: (Object _, StackTrace _) => true,
          );
          while (true) {
            final tick = Completer<bool>();
            final timer = Timer(
              const Duration(seconds: 5),
              () => tick.complete(false),
            );
            final complete = await Future.any([ready, tick.future]);
            timer.cancel();
            if (complete) break;
            await outgoing.write(_progress);
          }
          final request = await requestFuture;
          await outgoing.writeBytes(request, endType: _needEnd);
          return incoming.readStream(endType: _end, onEnd: markEnded);
        }

        return _receiveExchange!(
          head,
          requestBlobs,
          () => channel.failure != null,
        );
      }

      // A stalled callback cannot hold the socket open indefinitely, even if
      // it stops listening. Its future is still observed after cancellation.
      await Future.any<void>([
        runCallback(),
        channel.closed.then<void>((reason) => throw reason),
      ]);
      if (!ended) throw _notCommitted;
      received = true;
      await outgoing.write(_ack);
      await channel.finishWriting();
      _finish();
    } catch (error) {
      // A bad handshake must not consume the QR code or invoke the callback.
      if (identical(_active, channel)) {
        _finish(channel.failure ?? (error is _Failure ? error : _notCommitted));
      }
    } finally {
      _pending.remove(channel);
      channel.close();
      keys?.destroy();
    }
  }

  Future<void> _stopListening() {
    final closed = _listenerClosed;
    if (closed != null) return closed;
    _listening = false;
    _expiry.cancel();
    _secret.destroy();
    for (final peer in _pending.keys) {
      peer.close(_cancelled);
    }
    _pending.clear();
    return _listenerClosed = _listener.close().then<void>(
      (_) {},
      onError: (Object _) => throw _unavailable,
    );
  }

  void _finish([_Failure? error]) {
    if (_done.isCompleted) return;
    _stopListening().ignore();
    _active?.close(error ?? _interrupted);
    _active = null;
    if (error == null) {
      _done.complete();
    } else {
      _done.completeError(error);
    }
  }
}

/// Connects to and authenticates a one-shot LAN receiver using its QR code.
final class LanSender {
  LanSender._(this._channel, _Keys keys, this._version)
    : _outgoing = _Frames(_channel, keys.toReceiver),
      _incoming = _Frames(_channel, keys.toSender) {
    _channel.closed.then((_) {
      _source?.cancel().ignore();
      keys.destroy();
    });
  }

  static bool acceptsCode(String code, {bool allowLoopback = false}) {
    final pairing = _Pairing.parse(code, allowLoopback: allowLoopback);
    if (pairing == null) return false;
    pairing.secret.destroy();
    return true;
  }

  /// Tries the private addresses in the QR code. Completing [cancel] stops
  /// connection or authentication while a sender is not yet available.
  static Future<LanSender> connect(
    String code, {
    bool allowLoopback = false,
    Future<void>? cancel,
  }) async {
    final pairing = _Pairing.parse(code, allowLoopback: allowLoopback);
    if (pairing == null) throw _invalidCode;
    final cancellation = _ConnectCancellation(cancel);
    try {
      for (final address in pairing.addresses) {
        cancellation.check();
        _Channel? channel;
        _Keys? keys;
        var connected = false;
        try {
          final socket = await _dial(address, pairing.port, cancellation);
          channel = _Channel(socket);
          cancellation.abort = () => channel?.close(_cancelled);
          cancellation.check();
          final clientChallenge = _newChallenge();
          await channel.write([
            ..._helloMagic,
            pairing.version,
          ], clientChallenge);
          final response = await channel.read(_challengeBytes + _proofBytes);
          final serverChallenge = Uint8List.sublistView(
            response,
            0,
            _challengeBytes,
          );
          keys = await _Keys.derive(
            pairing.secret,
            clientChallenge,
            serverChallenge,
          );
          await keys.verifyProof(
            _serverProof,
            Uint8List.sublistView(response, _challengeBytes),
          );
          final proof = await keys.makeProof(_clientProof);
          keys.proof.destroy();
          await channel.write(proof.bytes);
          final sender = LanSender._(channel, keys, pairing.version);
          await sender._incoming.read(_ready);
          cancellation.check();
          channel.startTransfer();
          connected = true;
          return sender;
        } catch (_) {
          cancellation.check();
        } finally {
          cancellation.abort = null;
          if (!connected) {
            channel?.close();
            keys?.destroy();
          }
        }
      }
      throw _unreachable;
    } finally {
      pairing.secret.destroy();
    }
  }

  final _Channel _channel;
  final _Frames _outgoing;
  final _Frames _incoming;
  final int _version;
  StreamIterator<List<int>>? _source;
  bool _used = false;

  bool get supportsExchange => _version == 2;

  /// Streams the data exactly once. Success means the receiver authenticated
  /// the complete stream and its callback returned after committing it.
  /// An empty source chunk reports preparation progress without adding bytes
  /// to the received stream.
  Future<void> send(Stream<List<int>> data) async {
    if (_version != 1) {
      throw StateError('This pairing code requires two-phase exchange.');
    }
    await _sendImpl((ending) async {
      await _writeSource(data, endType: _end);
      ending();
    });
  }

  /// Streams [head], waits for the receiver's authenticated request, then
  /// streams the requested [tail] blobs and awaits commit acknowledgement.
  Future<void> sendExchange({
    required Stream<List<int>> head,
    required Stream<List<int>> Function(Uint8List request) tail,
  }) async {
    if (_version != 2) {
      throw StateError('This pairing code does not support delta exchange.');
    }
    if (_used) throw StateError('A LAN sender can only be used once.');
    _channel.checkOpen();
    _used = true;
    try {
      await _writeSource(head, endType: _headEnd);
      final request = await _incoming.readBytes(
        endType: _needEnd,
        maxBytes: _maxExchangeControlBytes,
      );
      _channel.checkOpen();
      var ending = false;
      final acknowledged = _readAcknowledgement(() => ending);
      await _writeSource(tail(request), endType: _end);
      _channel.checkOpen();
      ending = true;
      await _outgoing.write(_end);
      _channel.waitForCommit();
      if (!await acknowledged) throw _interrupted;
    } catch (error) {
      throw _channel.failure ?? (error is _Failure ? error : _interrupted);
    } finally {
      _channel.close();
      _source = null;
    }
  }

  Future<void> _sendImpl(
    Future<void> Function(void Function() markEnding) writeBody,
  ) async {
    if (_used) throw StateError('A LAN sender can only be used once.');
    _channel.checkOpen();
    _used = true;
    var ending = false;
    // Listen concurrently so a receiver failure cancels a stalled data source.
    final acknowledged = _readAcknowledgement(() => ending);
    try {
      await writeBody(() => ending = true);
      _channel.checkOpen();
      ending = true;
      await _outgoing.write(_end);
      _channel.waitForCommit();
      if (!await acknowledged) throw _interrupted;
    } catch (error) {
      throw _channel.failure ?? (error is _Failure ? error : _interrupted);
    } finally {
      _channel.close();
      _source = null;
    }
  }

  Future<void> _writeSource(
    Stream<List<int>> data, {
    required int endType,
  }) async {
    final input = _source = StreamIterator(data);
    try {
      while (await input.moveNext()) {
        final chunk = input.current;
        if (chunk.isEmpty) {
          await _outgoing.write(_progress);
          continue;
        }
        for (var offset = 0; offset < chunk.length; offset += _maxChunk) {
          final end = min(offset + _maxChunk, chunk.length);
          await _outgoing.write(_data, _slice(chunk, offset, end));
        }
      }
      if (endType != _end) {
        await _outgoing.write(endType);
      }
    } finally {
      _source = null;
      input.cancel().ignore();
    }
  }

  Future<bool> _readAcknowledgement(bool Function() ending) async {
    try {
      await _incoming.read(_ack);
      if (ending()) return true;
    } catch (_) {
      // The channel may already be closed by cancellation or the idle timer.
    }
    _channel.close();
    return false;
  }

  Future<void> close() async => _channel.close(_cancelled);
}

final class _Pairing {
  _Pairing(this.version, this.port, this.addresses, this.secret);

  final int version;
  final int port;
  final List<InternetAddress> addresses;
  final SecretKeyData secret;

  static final _tokenPattern = RegExp(r'^[A-Za-z0-9_-]{43}$');
  static final _ipv4Pattern = RegExp(
    r'^(?:(?:0|[1-9][0-9]{0,2})\.){3}(?:0|[1-9][0-9]{0,2})$',
  );

  static _Pairing? parse(String input, {required bool allowLoopback}) {
    if (input.length > 256) return null;
    final code = input.trim();
    final int version;
    final String rest;
    if (code.startsWith(_codePrefixV2)) {
      version = 2;
      rest = code.substring(_codePrefixV2.length);
    } else if (code.startsWith(_codePrefixV1)) {
      version = 1;
      rest = code.substring(_codePrefixV1.length);
    } else {
      return null;
    }
    final fields = rest.split(':');
    if (fields.length != 3 || !_tokenPattern.hasMatch(fields[2])) return null;
    final port = int.tryParse(fields[0]);
    if (port == null || port < 1024 || port > 65535 || '$port' != fields[0]) {
      return null;
    }

    final hosts = fields[1].split(',');
    if (hosts.length > _maxEndpoints) return null;
    final addresses = <InternetAddress>[];
    for (final host in hosts) {
      if (!_ipv4Pattern.hasMatch(host)) return null;
      final address = InternetAddress.tryParse(host);
      if (address == null ||
          addresses.contains(address) ||
          !_isLanAddress(address, allowLoopback: allowLoopback)) {
        return null;
      }
      addresses.add(address);
    }
    try {
      final bytes = base64Url.decode('${fields[2]}=');
      return _Pairing(
        version,
        port,
        addresses,
        SecretKeyData(bytes, overwriteWhenDestroyed: true),
      );
    } on FormatException {
      return null;
    }
  }
}

bool _isLanAddress(InternetAddress address, {bool allowLoopback = false}) {
  if (address.type != InternetAddressType.IPv4) return false;
  final bytes = address.rawAddress;
  return bytes[0] == 10 ||
      (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
      (bytes[0] == 192 && bytes[1] == 168) ||
      (bytes[0] == 169 && bytes[1] == 254) ||
      (allowLoopback && address.isLoopback);
}

Future<List<InternetAddress>> _localAddresses() async {
  final interfaces = await NetworkInterface.list(
    type: InternetAddressType.IPv4,
    includeLinkLocal: true,
  );
  final addresses = <InternetAddress>{
    for (final interface in interfaces)
      for (final address in interface.addresses)
        if (_isLanAddress(address)) address,
  };
  return [
    ...addresses.where((address) => !address.isLinkLocal),
    ...addresses.where((address) => address.isLinkLocal),
  ].take(_maxEndpoints).toList(growable: false);
}

final class _ConnectCancellation {
  _ConnectCancellation(Future<void>? signal) {
    signal?.then<void>((_) => _cancel(), onError: (Object _) => _cancel());
  }

  bool _cancelledByCaller = false;
  void Function()? abort;

  void _cancel() {
    _cancelledByCaller = true;
    abort?.call();
  }

  void check() {
    if (_cancelledByCaller) throw _cancelled;
  }
}

Future<Socket> _dial(
  InternetAddress address,
  int port,
  _ConnectCancellation cancellation,
) async {
  final result = Completer<Socket>();
  ConnectionTask<Socket>? task;
  void abort() {
    if (result.isCompleted) return;
    result.completeError(_unreachable);
    task?.cancel();
  }

  Future<void> start() async {
    try {
      final connection = task = await Socket.startConnect(address, port);
      if (result.isCompleted) connection.cancel();
      final socket = await connection.socket;
      if (result.isCompleted) {
        socket.destroy();
      } else {
        result.complete(socket);
      }
    } catch (_) {
      abort();
    }
  }

  cancellation.abort = abort;
  final timer = Timer(_connectTimeout, abort);
  unawaited(start());
  try {
    return await result.future;
  } finally {
    timer.cancel();
    cancellation.abort = null;
  }
}

List<int> _slice(List<int> bytes, int start, int end) {
  if (start == 0 && end == bytes.length) return bytes;
  if (bytes is Uint8List) return Uint8List.sublistView(bytes, start, end);
  final length = end - start;
  return Uint8List(length)..setRange(0, length, bytes, start);
}

Uint8List _newChallenge() {
  final bytes = Uint8List(_challengeBytes);
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = _random.nextInt(256);
  }
  return bytes;
}

final class _Keys {
  _Keys(this.proof, this.toReceiver, this.toSender);

  final SecretKeyData proof;
  final SecretKeyData toReceiver;
  final SecretKeyData toSender;

  static Future<_Keys> derive(
    SecretKeyData secret,
    Uint8List clientChallenge,
    Uint8List serverChallenge,
  ) async {
    final salt = Uint8List(2 * _challengeBytes)
      ..setAll(0, clientChallenge)
      ..setAll(_challengeBytes, serverChallenge);
    final material = await _hkdf.deriveKey(
      secretKey: secret,
      nonce: salt,
      info: _sessionLabel,
    );
    try {
      SecretKeyData keyAt(int start) => SecretKeyData(
        Uint8List(_keyBytes)..setRange(0, _keyBytes, material.bytes, start),
        overwriteWhenDestroyed: true,
      );
      return _Keys(keyAt(0), keyAt(_keyBytes), keyAt(2 * _keyBytes));
    } finally {
      material.destroy();
    }
  }

  Future<Mac> makeProof(List<int> role) =>
      _hmac.calculateMac(role, secretKey: proof);

  Future<void> verifyProof(List<int> role, Uint8List received) async {
    if (await makeProof(role) != Mac(received)) throw _interrupted;
  }

  void destroy() {
    proof.destroy();
    toReceiver.destroy();
    toSender.destroy();
  }
}

// A direction uses an implicit monotonic nonce. The authenticated header binds
// every frame's type and size; only an authenticated end frame terminates data.
final class _Frames {
  _Frames(this.channel, this.key);

  final _Channel channel;
  final SecretKeyData key;
  int _sequence = 0;

  Uint8List _nextNonce() {
    if (_sequence > 0xffffffff) throw _interrupted;
    return (ByteData(12)..setUint64(4, _sequence++)).buffer.asUint8List();
  }

  Future<void> write(int type, [List<int> bytes = const []]) async {
    channel.checkOpen();
    final header =
        (ByteData(_headerBytes)
              ..setUint8(0, type)
              ..setUint32(1, bytes.length))
            .buffer
            .asUint8List();
    final box = await _cipher.encrypt(
      bytes,
      secretKey: key,
      nonce: _nextNonce(),
      aad: header,
    );
    await channel.write(header, box.cipherText, box.mac.bytes);
    channel.activity();
  }

  Future<void> writeBytes(List<int> bytes, {required int endType}) async {
    for (var offset = 0; offset < bytes.length; offset += _maxChunk) {
      final end = min(offset + _maxChunk, bytes.length);
      await write(_data, _slice(bytes, offset, end));
    }
    await write(endType);
  }

  Future<({int type, List<int> bytes})> read(
    int expected, {
    int? alternate,
    bool allowProgress = false,
  }) async {
    final header = await channel.read(_headerBytes);
    final type = header[0];
    final length = ByteData.sublistView(header).getUint32(1);
    if ((type != expected &&
            type != alternate &&
            !(allowProgress && type == _progress)) ||
        (type == _data ? length == 0 || length > _maxChunk : length != 0)) {
      throw _interrupted;
    }
    final body = await channel.read(length + _tagBytes);
    final box = SecretBox(
      Uint8List.sublistView(body, 0, length),
      nonce: _nextNonce(),
      mac: Mac(Uint8List.sublistView(body, length)),
    );
    final bytes = await _cipher.decrypt(box, secretKey: key, aad: header);
    channel.checkOpen();
    channel.activity();
    return (type: type, bytes: bytes);
  }

  Stream<List<int>> readStream({
    required int endType,
    void Function()? onEnd,
  }) async* {
    try {
      while (true) {
        final frame = await read(
          _data,
          alternate: endType,
          allowProgress: true,
        );
        if (frame.type == endType) {
          onEnd?.call();
          return;
        }
        if (frame.type == _progress) continue;
        yield frame.bytes;
      }
    } catch (_) {
      throw channel.failure ?? _interrupted;
    }
  }

  Future<Uint8List> readBytes({
    required int endType,
    required int maxBytes,
  }) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in readStream(endType: endType)) {
      if (builder.length + chunk.length > maxBytes) throw _interrupted;
      builder.add(chunk);
    }
    return builder.takeBytes();
  }
}

// Reads one socket event at a time and flushes each frame before taking more
// source data, preserving backpressure in both directions.
final class _Channel {
  _Channel(this._socket) : _chunks = StreamIterator(_socket) {
    _socket.done.ignore();
    _timer = Timer(_handshakeTimeout, () => close(_idle));
  }

  final Socket _socket;
  final StreamIterator<Uint8List> _chunks;
  final _closed = Completer<_Failure>();
  Timer? _timer;
  final _sinceActivity = Stopwatch();
  Duration? _idleLimit;
  Uint8List? _buffer;
  int _offset = 0;
  _Failure? failure;

  Future<_Failure> get closed => _closed.future;

  void checkOpen() {
    final error = failure;
    if (error != null) throw error;
  }

  void startTransfer() => _startIdleLimit(_idleTimeout);

  // The source is finished. Allow a longer but bounded window for local
  // publication before the receiver acknowledges the verified transfer.
  void waitForCommit() => _startIdleLimit(_commitTimeout);

  void _startIdleLimit(Duration limit) {
    checkOpen();
    _idleLimit = limit;
    _sinceActivity
      ..reset()
      ..start();
    _timer?.cancel();
    _timer = Timer(limit, _checkIdle);
  }

  void activity() => _sinceActivity.reset();

  void _checkIdle() {
    final remaining = _idleLimit! - _sinceActivity.elapsed;
    if (remaining <= Duration.zero) {
      close(_idle);
    } else {
      _timer = Timer(remaining, _checkIdle);
    }
  }

  Future<Uint8List> read(int length) async {
    checkOpen();
    Uint8List? output;
    var copied = 0;
    while (true) {
      final chunk = _buffer;
      if (chunk != null) {
        final count = min(chunk.length - _offset, length - copied);
        final start = _offset;
        _offset += count;
        if (_offset == chunk.length) _buffer = null;
        if (copied == 0 && count == length) {
          return Uint8List.sublistView(chunk, start, start + count);
        }
        output ??= Uint8List(length);
        output.setRange(copied, copied + count, chunk, start);
        copied += count;
        if (copied == length) return output;
      }
      final more = await _chunks.moveNext();
      checkOpen();
      if (!more) throw _interrupted;
      _buffer = _chunks.current;
      _offset = 0;
    }
  }

  Future<void> write(
    List<int> first, [
    List<int>? second,
    List<int>? third,
  ]) async {
    checkOpen();
    _socket.add(first);
    if (second != null && second.isNotEmpty) _socket.add(second);
    if (third != null) _socket.add(third);
    await _socket.flush();
    checkOpen();
  }

  Future<void> finishWriting() async {
    checkOpen();
    await _socket.close();
    checkOpen();
  }

  void close([_Failure reason = _interrupted]) {
    if (failure != null) return;
    failure = reason;
    _timer?.cancel();
    _buffer = null;
    _socket.destroy();
    _chunks.cancel().ignore();
    _closed.complete(reason);
  }
}

final class _Failure implements Exception {
  const _Failure(this.message);
  final String message;

  @override
  String toString() => message;
}
