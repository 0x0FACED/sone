import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// Supported proxy protocols for external discovery and HTTP requests.
enum NetworkProxyType { socks5, http }

/// Failure categories reported by [NetworkProxyChecker].
enum ProxyCheckProblem {
  invalidConfig,
  unreachable,
  timeout,
  authRequired,
  authFailed,
  tunnelFailed,
  targetUnreachable,
}

/// Persisted user configuration for an outbound SOCKS5 or HTTP proxy.
@immutable
final class NetworkProxyPrefs {
  const NetworkProxyPrefs({
    this.enabled = false,
    this.type = NetworkProxyType.socks5,
    this.host = '',
    this.port = 1080,
    this.username = '',
    this.password = '',
  });

  static const int defaultSocks5Port = 1080;
  static const int defaultHttpPort = 8080;

  final bool enabled;
  final NetworkProxyType type;
  final String host;
  final int port;
  final String username;
  final String password;

  bool get hasCredentials => username.isNotEmpty || password.isNotEmpty;

  String get trimmedHost => _stripHostBrackets(host.trim());

  bool get isValid {
    final cleanHost = trimmedHost;
    if (cleanHost.isEmpty ||
        cleanHost.contains(RegExp(r'[\s/@:\\]')) ||
        port < 1 ||
        port > 65535) {
      return false;
    }
    return !username.contains(RegExp(r'[\r\n\x00]')) &&
        !password.contains(RegExp(r'[\r\n\x00]'));
  }

  /// Active proxy URI if enabled and valid, else `null`.
  ///
  /// Uses `socks5h` by default so DNS resolution happens remotely on the proxy.
  Uri? get activeUri => enabled ? toUri() : null;

  Uri? toUri({bool remoteDnsForSocks5 = true}) {
    if (!isValid) return null;
    final cleanHost = trimmedHost;
    final scheme = switch (type) {
      NetworkProxyType.socks5 => remoteDnsForSocks5 ? 'socks5h' : 'socks5',
      NetworkProxyType.http => 'http',
    };
    final userInfo = hasCredentials
        ? '${Uri.encodeComponent(username)}:${Uri.encodeComponent(password)}'
        : null;
    return Uri(scheme: scheme, userInfo: userInfo, host: cleanHost, port: port);
  }

  /// Non-secret summary safe for logs and UI subtitles.
  String get summaryLabel {
    final proto = type == NetworkProxyType.socks5 ? 'SOCKS5' : 'HTTP';
    final cleanHost = trimmedHost;
    if (cleanHost.isEmpty) return proto;
    return '$proto · $cleanHost:$port';
  }

  NetworkProxyPrefs copyWith({
    bool? enabled,
    NetworkProxyType? type,
    String? host,
    int? port,
    String? username,
    String? password,
  }) => NetworkProxyPrefs(
    enabled: enabled ?? this.enabled,
    type: type ?? this.type,
    host: host ?? this.host,
    port: port ?? this.port,
    username: username ?? this.username,
    password: password ?? this.password,
  );

  NetworkProxyPrefs normalized() => NetworkProxyPrefs(
    enabled: enabled,
    type: type,
    host: trimmedHost,
    port: port.clamp(1, 65535),
    username: username.trim(),
    password: password,
  );

  String encode() => jsonEncode(<String, Object?>{
    'enabled': enabled,
    'type': type.name,
    'host': trimmedHost,
    'port': port,
    'username': username,
    'password': password,
  });

  static NetworkProxyPrefs decode(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const NetworkProxyPrefs();
      final typeName = (decoded['type'] as String? ?? '').toLowerCase();
      final type = typeName == 'http'
          ? NetworkProxyType.http
          : NetworkProxyType.socks5;
      final portRaw = decoded['port'];
      final port = portRaw is num
          ? portRaw.toInt().clamp(1, 65535)
          : (type == NetworkProxyType.http
                ? defaultHttpPort
                : defaultSocks5Port);
      return NetworkProxyPrefs(
        enabled: decoded['enabled'] == true,
        type: type,
        host: _stripHostBrackets((decoded['host'] as String? ?? '').trim()),
        port: port,
        username: decoded['username'] as String? ?? '',
        password: decoded['password'] as String? ?? '',
      );
    } on FormatException {
      return const NetworkProxyPrefs();
    }
  }

  /// Removes userinfo credentials from error strings before UI display or logs.
  static String redactCredentials(String text, {Uri? proxyUri}) {
    var result = text.replaceAllMapped(
      RegExp(
        r'\b((?:https?|socks4a?|socks5h?)://)([^/\s:@]+):([^/\s@]+)@',
        caseSensitive: false,
      ),
      (match) => '${match.group(1)}***:***@',
    );
    if (proxyUri != null && proxyUri.userInfo.isNotEmpty) {
      result = result.replaceAll(proxyUri.userInfo, '***:***');
      final parts = proxyUri.userInfo.split(':');
      if (parts.length > 1 && parts[1].isNotEmpty) {
        result = result.replaceAll(parts[1], '***');
        final decodedPass = Uri.decodeComponent(parts[1]);
        if (decodedPass.isNotEmpty) {
          result = result.replaceAll(decodedPass, '***');
        }
      }
    }
    return result;
  }

  static String _stripHostBrackets(String raw) {
    if (raw.startsWith('[') && raw.endsWith(']') && raw.length > 2) {
      return raw.substring(1, raw.length - 1).trim();
    }
    return raw;
  }

  @override
  bool operator ==(Object other) =>
      other is NetworkProxyPrefs &&
      other.enabled == enabled &&
      other.type == type &&
      other.host == host &&
      other.port == port &&
      other.username == username &&
      other.password == password;

  @override
  int get hashCode =>
      Object.hash(enabled, type, host, port, username, password);
}

/// Applies an explicit proxy to the HTTP client constructed synchronously by
/// [createClient], without replacing the application's HTTP overrides.
T withDiscoveryProxy<T>(Uri? proxyUri, T Function() createClient) {
  if (proxyUri == null) return createClient();

  final overrides = _DiscoveryProxyOverrides(proxyUri);
  try {
    return HttpOverrides.runWithHttpOverrides(createClient, overrides);
  } finally {
    overrides.active = false;
  }
}

final class _DiscoveryProxyOverrides extends HttpOverrides {
  _DiscoveryProxyOverrides(Uri uri)
    : _previous = HttpOverrides.current,
      _proxy = _parseProxy(uri);

  final HttpOverrides? _previous;
  final NetworkProxyPrefs _proxy;
  bool active = true;

  @override
  String findProxyFromEnvironment(Uri url, Map<String, String>? environment) =>
      _previous?.findProxyFromEnvironment(url, environment) ??
      super.findProxyFromEnvironment(url, environment);

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    if (!active) {
      return _previous?.createHttpClient(context) ??
          super.createHttpClient(context);
    }
    active = false;

    final client = super.createHttpClient(context)
      ..connectionTimeout = const Duration(seconds: 15);
    final host = _proxy.host;
    final port = _proxy.port;
    final httpProxy = _proxy.type == NetworkProxyType.http;
    final authority = _proxyAuthority(host, port);
    // Let dart:io format plain HTTP requests for the HTTP proxy. For HTTPS,
    // negotiate CONNECT ourselves: the SDK also puts configured proxy
    // credentials on the request it sends inside the established tunnel.
    client.findProxy = (uri) =>
        httpProxy && uri.isScheme('http') ? 'PROXY $authority' : 'DIRECT';
    client.connectionFactory = (uri, proxyHost, proxyPort) => proxyHost != null
        ? Socket.startConnect(proxyHost, proxyPort!)
        : _startProxyTunnel(_proxy, uri, context);
    if (httpProxy && _proxy.hasCredentials) {
      client.addProxyCredentials(
        host,
        port,
        '',
        HttpClientBasicCredentials(_proxy.username, _proxy.password),
      );
    }
    return client;
  }
}

NetworkProxyPrefs _parseProxy(Uri uri) {
  final type = switch (uri.scheme) {
    'http' => NetworkProxyType.http,
    'socks5' || 'socks5h' => NetworkProxyType.socks5,
    _ => throw const FormatException('Unsupported discovery proxy protocol.'),
  };
  final host = uri.host;
  final port = type == NetworkProxyType.socks5 && !uri.hasPort
      ? NetworkProxyPrefs.defaultSocks5Port
      : uri.port;
  if (host.isEmpty || host.contains(';') || port < 1 || port > 65535) {
    throw const FormatException('Invalid discovery proxy endpoint.');
  }

  final userInfo = uri.userInfo;
  final separator = userInfo.indexOf(':');
  try {
    return NetworkProxyPrefs(
      type: type,
      host: host,
      port: port,
      username: Uri.decodeComponent(
        separator == -1 ? userInfo : userInfo.substring(0, separator),
      ),
      password: separator == -1
          ? ''
          : Uri.decodeComponent(userInfo.substring(separator + 1)),
    );
  } on FormatException {
    throw const FormatException('Invalid discovery proxy credentials.');
  }
}

String _proxyAuthority(String host, int port) =>
    host.contains(':') ? '[$host]:$port' : '$host:$port';

Future<ConnectionTask<Socket>> _startProxyTunnel(
  NetworkProxyPrefs proxy,
  Uri target,
  SecurityContext? context,
) {
  final result = Completer<Socket>();
  ConnectionTask<RawSocket>? pending;
  RawSocket? raw;

  Future<void> connect() async {
    RawSocket? transport;
    var handedOff = false;
    try {
      final task = pending = await RawSocket.startConnect(
        proxy.host,
        proxy.port,
      );
      if (result.isCompleted) task.cancel();
      final socket = raw = transport = await task.socket;
      if (result.isCompleted) return;

      final channel = _RawSocketChannel(socket);
      final secure = target.isScheme('https');
      final handshake = SocketNetworkProxyChecker(
        targetHost: target.host,
        targetPort: target.port == 0 ? (secure ? 443 : 80) : target.port,
      );
      final failure = switch (proxy.type) {
        NetworkProxyType.socks5 => await handshake._handshakeSocks5(
          channel,
          proxy,
          null,
        ),
        NetworkProxyType.http => await handshake._handshakeHttpConnect(
          channel,
          proxy,
          null,
        ),
      };
      if (failure != null) {
        throw SocketException(
          'Discovery proxy tunnel failed: ${failure.problem!.name}.',
        );
      }
      if (result.isCompleted) return;

      // A DIRECT connectionFactory supplies the completed TLS transport; the
      // SDK does not upgrade it. Raw sockets let cancellation close the TCP
      // connection even while the target is stalling the TLS handshake.
      final _RawSocketChannel connected;
      if (secure) {
        transport = await channel.secure(target.host, context: context);
        if (result.isCompleted) return;
        connected = _RawSocketChannel(transport);
      } else {
        connected = channel;
      }
      result.complete(_ProxyTunnelSocket(connected));
      handedOff = true;
    } catch (error, stackTrace) {
      if (!result.isCompleted) result.completeError(error, stackTrace);
    } finally {
      if (!handedOff && transport != null) unawaited(transport.close());
    }
  }

  unawaited(connect());
  return Future.value(
    ConnectionTask.fromSocket(result.future, () {
      if (result.isCompleted) return;
      result.completeError(
        const SocketException('Discovery proxy connection cancelled.'),
      );
      final socket = raw;
      if (socket == null) {
        pending?.cancel();
      } else {
        unawaited(socket.close());
      }
    }),
  );
}

/// Outcome of a live proxy connectivity test.
@immutable
final class ProxyCheckResult {
  const ProxyCheckResult({
    required this.ok,
    this.latency,
    this.problem,
    this.detail,
  });

  final bool ok;
  final Duration? latency;
  final ProxyCheckProblem? problem;
  final String? detail;
}

/// Tests whether a [NetworkProxyPrefs] endpoint is reachable and forwards traffic.
abstract interface class NetworkProxyChecker {
  Future<ProxyCheckResult> check(
    NetworkProxyPrefs prefs, {
    Duration timeout = const Duration(seconds: 7),
  });
}

/// Socket-level SOCKS5 (RFC 1928/1929) and HTTP CONNECT proxy checker.
final class SocketNetworkProxyChecker implements NetworkProxyChecker {
  const SocketNetworkProxyChecker({
    this.targetHost = 'www.youtube.com',
    this.targetPort = 443,
    this.verifyTlsAndHttp = true,
  });

  final String targetHost;
  final int targetPort;
  final bool verifyTlsAndHttp;

  @override
  Future<ProxyCheckResult> check(
    NetworkProxyPrefs prefs, {
    Duration timeout = const Duration(seconds: 7),
  }) async {
    final normalized = prefs.normalized();
    if (!normalized.isValid) {
      return const ProxyCheckResult(
        ok: false,
        problem: ProxyCheckProblem.invalidConfig,
      );
    }

    final stopwatch = Stopwatch()..start();
    RawSocket? rawSocket;
    RawSecureSocket? tlsSocket;
    _RawSocketChannel? channel;
    try {
      rawSocket = await RawSocket.connect(
        normalized.trimmedHost,
        normalized.port,
        timeout: timeout,
      );
      channel = _RawSocketChannel(rawSocket);

      final tunnelFailure = switch (normalized.type) {
        NetworkProxyType.socks5 => await _handshakeSocks5(
          channel,
          normalized,
          timeout,
        ),
        NetworkProxyType.http => await _handshakeHttpConnect(
          channel,
          normalized,
          timeout,
        ),
      };
      if (tunnelFailure != null) {
        return tunnelFailure;
      }

      if (verifyTlsAndHttp) {
        tlsSocket = await channel.secure(targetHost).timeout(timeout);
        final tlsChannel = _RawSocketChannel(tlsSocket);
        await tlsChannel.writeAll(
          utf8.encode(
            'HEAD /generate_204 HTTP/1.1\r\n'
            'Host: $targetHost\r\n'
            'User-Agent: Sone/1.5.2\r\n'
            'Connection: close\r\n'
            '\r\n',
          ),
          timeout,
        );
        final statusLine = await _readLine(tlsChannel, timeout);
        if (statusLine == null || !statusLine.startsWith('HTTP/1.')) {
          return ProxyCheckResult(
            ok: false,
            problem: ProxyCheckProblem.targetUnreachable,
            detail: statusLine,
          );
        }
      }

      stopwatch.stop();
      return ProxyCheckResult(ok: true, latency: stopwatch.elapsed);
    } on TimeoutException {
      return const ProxyCheckResult(
        ok: false,
        problem: ProxyCheckProblem.timeout,
      );
    } on HandshakeException catch (error) {
      return ProxyCheckResult(
        ok: false,
        problem: ProxyCheckProblem.targetUnreachable,
        detail: error.message,
      );
    } on SocketException catch (error) {
      return ProxyCheckResult(
        ok: false,
        problem: ProxyCheckProblem.unreachable,
        detail: error.message,
      );
    } catch (error) {
      return ProxyCheckResult(
        ok: false,
        problem: ProxyCheckProblem.tunnelFailed,
        detail: NetworkProxyPrefs.redactCredentials(
          error.toString(),
          proxyUri: normalized.toUri(),
        ),
      );
    } finally {
      try {
        tlsSocket?.close();
      } catch (_) {}
      try {
        rawSocket?.close();
      } catch (_) {}
    }
  }

  Future<ProxyCheckResult?> _handshakeSocks5(
    _RawSocketChannel channel,
    NetworkProxyPrefs prefs,
    Duration? timeout,
  ) async {
    final userBytes = utf8.encode(prefs.username);
    final passBytes = utf8.encode(prefs.password);
    if (userBytes.length > 255 || passBytes.length > 255) {
      return const ProxyCheckResult(
        ok: false,
        problem: ProxyCheckProblem.invalidConfig,
      );
    }

    final offerAuth = prefs.hasCredentials;
    await channel.writeAll(
      offerAuth
          ? const <int>[0x05, 0x02, 0x00, 0x02]
          : const <int>[0x05, 0x01, 0x00],
      timeout,
    );

    final methodReply = await channel.readExact(2, timeout);
    if (methodReply[0] != 0x05) {
      return ProxyCheckResult(
        ok: false,
        problem: ProxyCheckProblem.tunnelFailed,
        detail: 'SOCKS version ${methodReply[0]}',
      );
    }
    final chosenMethod = methodReply[1];
    if (chosenMethod == 0xFF) {
      return ProxyCheckResult(
        ok: false,
        problem: offerAuth
            ? ProxyCheckProblem.authFailed
            : ProxyCheckProblem.authRequired,
      );
    }
    if (chosenMethod == 0x02) {
      if (!offerAuth) {
        return const ProxyCheckResult(
          ok: false,
          problem: ProxyCheckProblem.authRequired,
        );
      }
      await channel.writeAll(<int>[
        0x01,
        userBytes.length,
        ...userBytes,
        passBytes.length,
        ...passBytes,
      ], timeout);
      final authReply = await channel.readExact(2, timeout);
      if (authReply[0] != 0x01 || authReply[1] != 0x00) {
        return const ProxyCheckResult(
          ok: false,
          problem: ProxyCheckProblem.authFailed,
        );
      }
    } else if (chosenMethod != 0x00) {
      return ProxyCheckResult(
        ok: false,
        problem: ProxyCheckProblem.tunnelFailed,
        detail: 'Unsupported SOCKS5 auth method $chosenMethod',
      );
    }

    final address = InternetAddress.tryParse(targetHost);
    final hostBytes = address?.rawAddress ?? utf8.encode(targetHost);
    if (hostBytes.isEmpty || hostBytes.length > 255) {
      return const ProxyCheckResult(
        ok: false,
        problem: ProxyCheckProblem.invalidConfig,
      );
    }
    await channel.writeAll(<int>[
      0x05,
      0x01,
      0x00,
      if (address == null) ...[
        0x03,
        hostBytes.length,
      ] else if (address.type == InternetAddressType.IPv4)
        0x01
      else
        0x04,
      ...hostBytes,
      (targetPort >> 8) & 0xFF,
      targetPort & 0xFF,
    ], timeout);

    final head = await channel.readExact(4, timeout);
    if (head[0] != 0x05) {
      return ProxyCheckResult(
        ok: false,
        problem: ProxyCheckProblem.tunnelFailed,
        detail: 'SOCKS5 bad reply version ${head[0]}',
      );
    }
    final rep = head[1];
    final atyp = head[3];
    switch (atyp) {
      case 0x01:
        await channel.readExact(6, timeout);
      case 0x03:
        final len = (await channel.readExact(1, timeout))[0];
        await channel.readExact(len + 2, timeout);
      case 0x04:
        await channel.readExact(18, timeout);
      default:
        return ProxyCheckResult(
          ok: false,
          problem: ProxyCheckProblem.tunnelFailed,
          detail: 'Unsupported ATYP $atyp',
        );
    }

    if (rep != 0x00) {
      return ProxyCheckResult(
        ok: false,
        problem: rep == 0x03 || rep == 0x04 || rep == 0x05
            ? ProxyCheckProblem.targetUnreachable
            : ProxyCheckProblem.tunnelFailed,
        detail: 'SOCKS5 reply 0x${rep.toRadixString(16)}',
      );
    }
    return null;
  }

  Future<ProxyCheckResult?> _handshakeHttpConnect(
    _RawSocketChannel channel,
    NetworkProxyPrefs prefs,
    Duration? timeout,
  ) async {
    final authority = _proxyAuthority(targetHost, targetPort);
    final buffer = StringBuffer()
      ..write('CONNECT $authority HTTP/1.1\r\n')
      ..write('Host: $authority\r\n')
      ..write('Proxy-Connection: Keep-Alive\r\n');
    if (prefs.hasCredentials) {
      final token = base64Encode(
        utf8.encode('${prefs.username}:${prefs.password}'),
      );
      buffer.write('Proxy-Authorization: Basic $token\r\n');
    }
    buffer.write('\r\n');

    await channel.writeAll(utf8.encode(buffer.toString()), timeout);

    final statusLine = await _readLine(channel, timeout);
    if (statusLine == null) {
      return const ProxyCheckResult(
        ok: false,
        problem: ProxyCheckProblem.tunnelFailed,
        detail: 'Empty proxy response',
      );
    }
    while (true) {
      final line = await _readLine(channel, timeout);
      if (line == null || line.isEmpty) break;
    }

    final match = RegExp(r'^HTTP/\d\.\d\s+(\d{3})').firstMatch(statusLine);
    final code = match != null ? int.tryParse(match.group(1)!) : null;
    if (code == 200) return null;
    if (code == 407) {
      return ProxyCheckResult(
        ok: false,
        problem: prefs.hasCredentials
            ? ProxyCheckProblem.authFailed
            : ProxyCheckProblem.authRequired,
        detail: statusLine,
      );
    }
    return ProxyCheckResult(
      ok: false,
      problem: ProxyCheckProblem.tunnelFailed,
      detail: statusLine,
    );
  }

  Future<String?> _readLine(
    _RawSocketChannel channel,
    Duration? timeout,
  ) async {
    final bytes = <int>[];
    while (bytes.length < 4096) {
      final next = await channel.readByteOrNull(timeout);
      if (next == null) {
        return bytes.isEmpty ? null : utf8.decode(bytes, allowMalformed: true);
      }
      if (next == 0x0A) {
        if (bytes.isNotEmpty && bytes.last == 0x0D) {
          bytes.removeLast();
        }
        return utf8.decode(bytes, allowMalformed: true);
      }
      bytes.add(next);
    }
    return utf8.decode(bytes, allowMalformed: true);
  }
}

final class _RawSocketChannel {
  _RawSocketChannel(this.socket) {
    socket.writeEventsEnabled = false;
    _subscription = socket.listen(_onEvent, onError: _onError, onDone: _onDone);
  }

  final RawSocket socket;
  late final StreamSubscription<RawSocketEvent> _subscription;
  final Queue<int> _buffer = Queue<int>();
  StreamController<Uint8List>? _incoming;
  Completer<void>? _readWaiter;
  Completer<void>? _writeWaiter;
  Object? _error;
  bool _closed = false;

  Future<RawSecureSocket> secure(String host, {SecurityContext? context}) {
    if (_buffer.isNotEmpty) {
      throw const SocketException(
        'Unexpected data before proxy TLS handshake.',
      );
    }
    return RawSecureSocket.secure(
      socket,
      subscription: _subscription,
      host: host,
      context: context,
    );
  }

  Stream<Uint8List> takeStream() {
    socket.readEventsEnabled = false;
    final incoming = _incoming = StreamController<Uint8List>(
      sync: true,
      onListen: () => socket.readEventsEnabled = !_closed,
      onPause: () => socket.readEventsEnabled = false,
      onResume: () => socket.readEventsEnabled = !_closed,
      onCancel: () => socket.shutdown(SocketDirection.receive),
    );
    if (_buffer.isNotEmpty) {
      final remaining = Uint8List(_buffer.length);
      for (var i = 0; i < remaining.length; ++i) {
        remaining[i] = _buffer.removeFirst();
      }
      incoming.add(remaining);
    }
    if (_error case final error?) incoming.addError(error);
    if (_closed) unawaited(incoming.close());
    return incoming.stream;
  }

  void _onEvent(RawSocketEvent event) {
    switch (event) {
      case RawSocketEvent.read:
        final chunk = socket.read();
        if (chunk != null && chunk.isNotEmpty) {
          final incoming = _incoming;
          if (incoming == null) {
            _buffer.addAll(chunk);
          } else if (!incoming.isClosed) {
            incoming.add(chunk);
          }
        }
        _wakeRead();
      case RawSocketEvent.write:
        _wakeWrite();
      case RawSocketEvent.readClosed:
      case RawSocketEvent.closed:
        _onDone();
    }
  }

  void _onError(Object error) {
    _error = error;
    final incoming = _incoming;
    if (incoming != null && !incoming.isClosed) incoming.addError(error);
    _onDone();
  }

  void _onDone() {
    _closed = true;
    final incoming = _incoming;
    if (incoming != null && !incoming.isClosed) unawaited(incoming.close());
    _wakeRead();
    _wakeWrite();
  }

  void _wakeRead() {
    final waiter = _readWaiter;
    _readWaiter = null;
    if (waiter != null && !waiter.isCompleted) waiter.complete();
  }

  void _wakeWrite() {
    final waiter = _writeWaiter;
    _writeWaiter = null;
    if (waiter != null && !waiter.isCompleted) waiter.complete();
  }

  Future<void> writeAll(List<int> bytes, [Duration? timeout]) async {
    var offset = 0;
    while (offset < bytes.length) {
      if (_error != null) throw _error!;
      if (_closed) throw const SocketException('Proxy connection closed.');
      final written = socket.write(bytes, offset);
      offset += written;
      if (offset < bytes.length) {
        final waiter = _writeWaiter ??= Completer<void>();
        socket.writeEventsEnabled = true;
        await (timeout == null
            ? waiter.future
            : waiter.future.timeout(timeout));
      }
    }
  }

  Future<int?> readByteOrNull(Duration? timeout) async {
    while (_buffer.isEmpty) {
      if (_error != null) throw _error!;
      if (_closed) return null;
      final waiter = _readWaiter ??= Completer<void>();
      await (timeout == null ? waiter.future : waiter.future.timeout(timeout));
    }
    return _buffer.removeFirst();
  }

  Future<List<int>> readExact(int count, Duration? timeout) async {
    final out = Uint8List(count);
    for (var i = 0; i < count; i++) {
      final b = await readByteOrNull(timeout);
      if (b == null) {
        throw const SocketException('Proxy closed connection unexpectedly.');
      }
      out[i] = b;
    }
    return out;
  }
}

/// Adapts the negotiated RawSocket for HttpClient's Socket connection factory.
final class _ProxyTunnelSocket extends Stream<Uint8List> implements Socket {
  _ProxyTunnelSocket(_RawSocketChannel channel)
    : _socket = channel.socket,
      _incoming = channel.takeStream(),
      _sink = IOSink(_RawSocketSink(channel));

  final RawSocket _socket;
  final Stream<Uint8List> _incoming;
  final IOSink _sink;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _incoming.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  InternetAddress get address => _socket.address;
  @override
  InternetAddress get remoteAddress => _socket.remoteAddress;
  @override
  int get port => _socket.port;
  @override
  int get remotePort => _socket.remotePort;
  @override
  bool setOption(SocketOption option, bool enabled) =>
      _socket.setOption(option, enabled);
  @override
  Uint8List getRawOption(RawSocketOption option) =>
      _socket.getRawOption(option);
  @override
  void setRawOption(RawSocketOption option) => _socket.setRawOption(option);
  @override
  void destroy() => unawaited(_socket.close());

  @override
  Encoding get encoding => _sink.encoding;
  @override
  set encoding(Encoding value) => _sink.encoding = value;
  @override
  void add(List<int> data) => _sink.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      throw UnsupportedError('Cannot send errors on sockets.');
  @override
  Future<dynamic> addStream(Stream<List<int>> stream) =>
      _sink.addStream(stream);
  @override
  Future<dynamic> flush() => _sink.flush();
  @override
  Future<dynamic> close() => _sink.close();
  @override
  Future<dynamic> get done => _sink.done;
  @override
  void write(Object? object) => _sink.write(object);
  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      _sink.writeAll(objects, separator);
  @override
  void writeCharCode(int charCode) => _sink.writeCharCode(charCode);
  @override
  void writeln([Object? object = '']) => _sink.writeln(object);
}

final class _RawSocketSink implements StreamConsumer<List<int>> {
  _RawSocketSink(this._channel);

  final _RawSocketChannel _channel;

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      await _channel.writeAll(chunk);
    }
  }

  @override
  Future<void> close() async => _channel.socket.shutdown(SocketDirection.send);
}
