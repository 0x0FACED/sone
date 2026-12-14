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
        // Hand the active RawSocket subscription cleanly to RawSecureSocket
        // without cancelling it, because cancelling closes the TCP socket.
        tlsSocket = await RawSecureSocket.secure(
          rawSocket,
          subscription: channel.subscription,
          host: targetHost,
        ).timeout(timeout);
        final tlsChannel = _RawSocketChannel(tlsSocket);
        await tlsChannel.writeAll(
          utf8.encode(
            'HEAD /generate_204 HTTP/1.1\r\n'
            'Host: $targetHost\r\n'
            'User-Agent: Sone/1.4.0\r\n'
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
    Duration timeout,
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
      if (authReply[1] != 0x00) {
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

    final hostBytes = utf8.encode(targetHost);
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
      0x03,
      hostBytes.length,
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
    Duration timeout,
  ) async {
    final buffer = StringBuffer()
      ..write('CONNECT $targetHost:$targetPort HTTP/1.1\r\n')
      ..write('Host: $targetHost:$targetPort\r\n')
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

  Future<String?> _readLine(_RawSocketChannel channel, Duration timeout) async {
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
  _RawSocketChannel(this._socket) {
    subscription = _socket.listen(_onEvent, onError: _onError, onDone: _onDone);
  }

  final RawSocket _socket;
  late final StreamSubscription<RawSocketEvent> subscription;
  final Queue<int> _buffer = Queue<int>();
  Completer<void>? _readWaiter;
  Completer<void>? _writeWaiter;
  Object? _error;
  bool _closed = false;

  void _onEvent(RawSocketEvent event) {
    switch (event) {
      case RawSocketEvent.read:
        if (_socket.available() > 0) {
          final chunk = _socket.read();
          if (chunk != null && chunk.isNotEmpty) {
            _buffer.addAll(chunk);
          }
        }
        _wakeRead();
      case RawSocketEvent.write:
        _wakeWrite();
      case RawSocketEvent.readClosed:
      case RawSocketEvent.closed:
        _closed = true;
        _wakeRead();
        _wakeWrite();
    }
  }

  void _onError(Object error) {
    _error = error;
    _closed = true;
    _wakeRead();
    _wakeWrite();
  }

  void _onDone() {
    _closed = true;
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

  Future<void> writeAll(List<int> bytes, Duration timeout) async {
    var offset = 0;
    while (offset < bytes.length) {
      if (_error != null) throw _error!;
      if (_closed) throw const SocketException('Proxy connection closed.');
      final written = _socket.write(bytes, offset);
      offset += written;
      if (offset < bytes.length) {
        final waiter = _writeWaiter ??= Completer<void>();
        await waiter.future.timeout(timeout);
      }
    }
  }

  Future<int?> readByteOrNull(Duration timeout) async {
    while (_buffer.isEmpty) {
      if (_error != null) throw _error!;
      if (_closed) return null;
      final waiter = _readWaiter ??= Completer<void>();
      await waiter.future.timeout(timeout);
    }
    return _buffer.removeFirst();
  }

  Future<List<int>> readExact(int count, Duration timeout) async {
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
