import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/l10n/generated/app_localizations.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/network_proxy.dart';
import 'package:sone/src/playback.dart';
import 'package:sone/src/shell/model.dart';
import 'package:sone/src/shell/settings_view.dart';

void main() {
  group('NetworkProxyPrefs', () {
    test('encodes, decodes, builds URI, and redacts credentials', () {
      const prefs = NetworkProxyPrefs(
        enabled: true,
        type: NetworkProxyType.socks5,
        host: '127.0.0.1',
        port: 1080,
        username: 'user:1',
        password: 'p@ss/word',
      );
      final encoded = prefs.encode();
      final decoded = NetworkProxyPrefs.decode(encoded);
      expect(decoded, prefs);
      expect(
        decoded.activeUri?.toString(),
        'socks5h://user%3A1:p%40ss%2Fword@127.0.0.1:1080',
      );

      final httpPrefs = prefs.copyWith(type: NetworkProxyType.http, port: 8080);
      expect(
        httpPrefs.activeUri?.toString(),
        'http://user%3A1:p%40ss%2Fword@127.0.0.1:8080',
      );
      expect(httpPrefs.copyWith(enabled: false).activeUri, isNull);

      final leaked =
          'ERROR connecting via socks5h://user%3A1:p%40ss%2Fword@127.0.0.1:1080 (p@ss/word)';
      final scrubbed = NetworkProxyPrefs.redactCredentials(
        leaked,
        proxyUri: prefs.activeUri,
      );
      expect(scrubbed, isNot(contains('p%40ss%2Fword')));
      expect(scrubbed, isNot(contains('p@ss/word')));
      expect(scrubbed, contains('***'));
    });

    test('validates host and port bounds', () {
      expect(
        const NetworkProxyPrefs(host: '127.0.0.1', port: 1080).isValid,
        isTrue,
      );
      expect(const NetworkProxyPrefs(host: '', port: 1080).isValid, isFalse);
      expect(
        const NetworkProxyPrefs(host: 'bad host', port: 1080).isValid,
        isFalse,
      );
      expect(
        const NetworkProxyPrefs(host: '127.0.0.1', port: 0).isValid,
        isFalse,
      );
      expect(
        const NetworkProxyPrefs(host: '127.0.0.1', port: 70000).isValid,
        isFalse,
      );
    });
  });

  group('SocketNetworkProxyChecker', () {
    test('verifies SOCKS5 without authentication', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);

      server.listen((socket) async {
        final reader = _FrameReader(socket);
        final greeting = await reader.readExact(3);
        expect(greeting, const [0x05, 0x01, 0x00]);
        socket.add(const [0x05, 0x00]);
        await socket.flush();

        final head = await reader.readExact(5);
        expect(head.sublist(0, 4), const [0x05, 0x01, 0x00, 0x03]);
        final domainLen = head[4];
        final rest = await reader.readExact(domainLen + 2);
        expect(utf8.decode(rest.sublist(0, domainLen)), 'www.youtube.com');
        expect((rest[domainLen] << 8) | rest[domainLen + 1], 443);

        socket.add(const [0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]);
        await socket.flush();
        await socket.close();
      });

      final checker = const SocketNetworkProxyChecker(verifyTlsAndHttp: false);
      final result = await checker.check(
        NetworkProxyPrefs(
          enabled: true,
          type: NetworkProxyType.socks5,
          host: '127.0.0.1',
          port: server.port,
        ),
      );
      expect(result.ok, isTrue, reason: '${result.problem}: ${result.detail}');
      expect(result.latency, isNotNull);
    });

    test(
      'verifies SOCKS5 username/password auth and detects bad credentials',
      () async {
        final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(server.close);

        server.listen((socket) async {
          final reader = _FrameReader(socket);
          final greetingHead = await reader.readExact(2);
          expect(greetingHead[0], 0x05);
          final methods = await reader.readExact(greetingHead[1]);
          if (!methods.contains(0x02)) {
            socket.add(const [0x05, 0xFF]);
            await socket.close();
            return;
          }
          socket.add(const [0x05, 0x02]);
          await socket.flush();

          final authHead = await reader.readExact(2);
          expect(authHead[0], 0x01);
          final user = utf8.decode(await reader.readExact(authHead[1]));
          final passLen = (await reader.readExact(1))[0];
          final pass = utf8.decode(await reader.readExact(passLen));

          if (user == 'alice' && pass == 's3cr3t') {
            socket.add(const [0x01, 0x00]);
            await socket.flush();
            final reqHead = await reader.readExact(5);
            await reader.readExact(reqHead[4] + 2);
            socket.add(const [0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]);
            await socket.flush();
          } else {
            socket.add(const [0x01, 0x01]);
            await socket.flush();
          }
          await socket.close();
        });

        const checker = SocketNetworkProxyChecker(verifyTlsAndHttp: false);

        final missingAuth = await checker.check(
          NetworkProxyPrefs(
            enabled: true,
            type: NetworkProxyType.socks5,
            host: '127.0.0.1',
            port: server.port,
          ),
        );
        expect(missingAuth.ok, isFalse);
        expect(missingAuth.problem, ProxyCheckProblem.authRequired);

        final badAuth = await checker.check(
          NetworkProxyPrefs(
            enabled: true,
            type: NetworkProxyType.socks5,
            host: '127.0.0.1',
            port: server.port,
            username: 'alice',
            password: 'wrong',
          ),
        );
        expect(badAuth.ok, isFalse);
        expect(badAuth.problem, ProxyCheckProblem.authFailed);

        final okAuth = await checker.check(
          NetworkProxyPrefs(
            enabled: true,
            type: NetworkProxyType.socks5,
            host: '127.0.0.1',
            port: server.port,
            username: 'alice',
            password: 's3cr3t',
          ),
        );
        expect(okAuth.ok, isTrue);
      },
    );

    test('verifies HTTP CONNECT with Basic auth and 407 failure', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);

      final expectedToken = base64Encode(utf8.encode('bob:pass123'));
      server.listen((socket) async {
        final lines = await utf8.decoder
            .bind(socket)
            .transform(const LineSplitter())
            .takeWhile((line) => line.isNotEmpty)
            .toList();
        final authHeader = lines.firstWhere(
          (l) => l.toLowerCase().startsWith('proxy-authorization:'),
          orElse: () => '',
        );
        if (authHeader == 'Proxy-Authorization: Basic $expectedToken') {
          socket.write('HTTP/1.1 200 Connection Established\r\n\r\n');
        } else {
          socket.write(
            'HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic\r\n\r\n',
          );
        }
        await socket.flush();
        await socket.close();
      });

      const checker = SocketNetworkProxyChecker(verifyTlsAndHttp: false);
      final noCreds = await checker.check(
        NetworkProxyPrefs(
          enabled: true,
          type: NetworkProxyType.http,
          host: '127.0.0.1',
          port: server.port,
        ),
      );
      expect(noCreds.ok, isFalse);
      expect(noCreds.problem, ProxyCheckProblem.authRequired);

      final wrongCreds = await checker.check(
        NetworkProxyPrefs(
          enabled: true,
          type: NetworkProxyType.http,
          host: '127.0.0.1',
          port: server.port,
          username: 'bob',
          password: 'bad',
        ),
      );
      expect(wrongCreds.ok, isFalse);
      expect(wrongCreds.problem, ProxyCheckProblem.authFailed);

      final valid = await checker.check(
        NetworkProxyPrefs(
          enabled: true,
          type: NetworkProxyType.http,
          host: '127.0.0.1',
          port: server.port,
          username: 'bob',
          password: 'pass123',
        ),
      );
      expect(valid.ok, isTrue);
    });

    test('reports unreachable for closed port', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final unusedPort = server.port;
      await server.close();

      const checker = SocketNetworkProxyChecker(verifyTlsAndHttp: false);
      final res = await checker.check(
        NetworkProxyPrefs(
          enabled: true,
          type: NetworkProxyType.socks5,
          host: '127.0.0.1',
          port: unusedPort,
        ),
        timeout: const Duration(seconds: 2),
      );
      expect(res.ok, isFalse);
      expect(
        res.problem,
        anyOf(ProxyCheckProblem.unreachable, ProxyCheckProblem.timeout),
      );
    });
  });

  group('withDiscoveryProxy', () {
    const user = 'test@user';
    const password = 'test;:pass';
    final authorization =
        'proxy-authorization: Basic '
        '${base64Encode(utf8.encode('$user:$password'))}';

    Uri proxyUri(String scheme, int port, {bool authenticate = true}) => Uri(
      scheme: scheme,
      host: InternetAddress.loopbackIPv4.address,
      port: port,
      userInfo: authenticate
          ? '${Uri.encodeComponent(user)}:${Uri.encodeComponent(password)}'
          : null,
    );

    for (final scheme in ['socks5h', 'socks5']) {
      test(
        '$scheme sends the target hostname and decoded credentials',
        () async {
          await _withProxy(
            (socket) async {
              final reader = _FrameReader(socket);
              expect(await reader.readExact(4), [0x05, 0x02, 0x00, 0x02]);
              socket.add([0x05, 0x02]);
              await socket.flush();
              expect(await reader.readExact(2), [0x01, user.length]);
              expect(utf8.decode(await reader.readExact(user.length)), user);
              expect(await reader.readExact(1), [password.length]);
              expect(
                utf8.decode(await reader.readExact(password.length)),
                password,
              );
              socket.add([0x01, 0x00]);
              await socket.flush();

              await _acceptDiscoverySocksTunnel(socket, reader, port: 8765);
              final headers = await reader.readHttpHead();
              expect(headers.first, 'GET /lookup HTTP/1.1');
              expect(headers, contains('host: discovery.invalid:8765'));
              _respondOk(socket);
              await socket.flush();
            },
            (port) async {
              final client = withDiscoveryProxy(
                proxyUri(scheme, port),
                HttpClient.new,
              );
              addTearDown(() => client.close(force: true));
              final request = await client.getUrl(
                Uri.parse('http://discovery.invalid:8765/lookup'),
              );
              expect(
                await utf8.decoder.bind(await request.close()).join(),
                'ok',
              );
            },
          );
        },
      );
    }

    test('rejects SOCKS5 authentication without retrying direct', () async {
      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => origin.close(force: true));
      origin.listen((request) async {
        request.response.write('direct connection');
        await request.response.close();
      });
      await _withProxy(
        (socket) async {
          expect(await _FrameReader(socket).readExact(4), [5, 2, 0, 2]);
          socket.add([0x05, 0xff]);
          await socket.flush();
        },
        (port) async {
          final client = withDiscoveryProxy(
            proxyUri('socks5h', port),
            HttpClient.new,
          );
          addTearDown(() => client.close(force: true));
          await expectLater(
            client.getUrl(Uri.parse('http://127.0.0.1:${origin.port}/')),
            throwsA(
              isA<SocketException>()
                  .having(
                    (error) => error.message,
                    'message',
                    contains('authFailed'),
                  )
                  .having(
                    (error) => error.message,
                    'message',
                    isNot(contains(password)),
                  ),
            ),
          );
        },
      );
    });

    test(
      'sends absolute-form plain HTTP requests with proxy credentials',
      () async {
        await _withProxy(
          (socket) async {
            final headers = await _FrameReader(socket).readHttpHead();
            expect(
              headers.first,
              'GET http://discovery.invalid/lookup HTTP/1.1',
            );
            expect(headers, contains(authorization));
            _respondOk(socket);
            await socket.flush();
          },
          (port) async {
            final client = withDiscoveryProxy(
              proxyUri('http', port),
              HttpClient.new,
            );
            addTearDown(() => client.close(force: true));
            final request = await client.getUrl(
              Uri.parse('http://discovery.invalid/lookup'),
            );
            expect(await utf8.decoder.bind(await request.close()).join(), 'ok');
          },
        );
      },
    );

    for (final scheme in ['http', 'socks5h']) {
      test('validates TLS for the target through $scheme', () async {
        final certificate = utf8.encode(_testCertificate);
        final serverContext = SecurityContext()
          ..useCertificateChainBytes(certificate)
          ..usePrivateKeyBytes(utf8.encode(_testPrivateKey));
        final clientContext = SecurityContext()
          ..setTrustedCertificatesBytes(certificate);
        await _withProxy(
          (socket) async {
            final reader = _FrameReader(socket);
            if (scheme == 'http') {
              final headers = await reader.readHttpHead();
              expect(headers.first, 'CONNECT discovery.invalid:443 HTTP/1.1');
              expect(headers, contains(authorization));
              socket.write('HTTP/1.1 200 Connection Established\r\n\r\n');
              await socket.flush();
            } else {
              expect(await reader.readExact(3), [5, 1, 0]);
              socket.add([5, 0]);
              await socket.flush();
              await _acceptDiscoverySocksTunnel(socket, reader, port: 443);
            }

            final tls = await SecureSocket.secureServer(socket, serverContext);
            addTearDown(tls.destroy);
            final headers = await _FrameReader(tls).readHttpHead();
            expect(headers.first, 'GET /lookup HTTP/1.1');
            expect(
              headers,
              isNot(contains(startsWith('proxy-authorization:'))),
            );
            _respondOk(tls);
            await tls.flush();
          },
          (port) async {
            final client = withDiscoveryProxy(
              proxyUri(scheme, port, authenticate: scheme == 'http'),
              () => HttpClient(context: clientContext),
            );
            addTearDown(() => client.close(force: true));
            final request = await client.getUrl(
              Uri.parse('https://discovery.invalid/lookup'),
            );
            expect(await utf8.decoder.bind(await request.close()).join(), 'ok');
          },
        );
      });
    }

    test('closing the client cancels a stalled SOCKS handshake', () async {
      final greeting = Completer<void>();
      await _withProxy(
        (socket) async {
          final reader = _FrameReader(socket);
          expect(await reader.readExact(3), [5, 1, 0]);
          greeting.complete();
          expect(await reader.readByte(), isNull);
        },
        (port) async {
          final client = withDiscoveryProxy(
            proxyUri('socks5h', port, authenticate: false),
            HttpClient.new,
          );
          addTearDown(() => client.close(force: true));
          final failure = expectLater(
            client.getUrl(Uri.parse('https://discovery.invalid')),
            throwsA(isA<SocketException>()),
          );
          await greeting.future;
          client.close(force: true);
          await failure;
        },
      );
    });

    test('connection timeout closes a tunnel stalled during TLS', () async {
      await _withProxy(
        (socket) async {
          final reader = _FrameReader(socket);
          expect(await reader.readExact(3), [5, 1, 0]);
          socket.add([5, 0]);
          await socket.flush();
          await _acceptDiscoverySocksTunnel(socket, reader, port: 443);
          expect(await reader.readByte(), 0x16); // TLS handshake record.
          while (await reader.readByte() != null) {}
        },
        (port) async {
          final client = withDiscoveryProxy(
            proxyUri('socks5h', port, authenticate: false),
            HttpClient.new,
          )..connectionTimeout = const Duration(seconds: 2);
          addTearDown(() => client.close(force: true));
          await expectLater(
            client.getUrl(Uri.parse('https://discovery.invalid')),
            throwsA(
              isA<SocketException>().having(
                (error) => error.message,
                'message',
                contains('timed out'),
              ),
            ),
          );
        },
      );
    });

    test('only overrides the eagerly created discovery client', () async {
      final surrounding = _CountingHttpOverrides();
      await HttpOverrides.runWithHttpOverrides(() async {
        withDiscoveryProxy(null, HttpClient.new).close();
        expect(surrounding.creations, 1);

        late Future<HttpClient> deferred;
        withDiscoveryProxy(proxyUri('socks5h', 1080), () {
          final discovery = HttpClient();
          HttpClient().close();
          deferred = Future.microtask(HttpClient.new);
          return discovery;
        }).close();

        expect(HttpOverrides.current, same(surrounding));
        (await deferred).close();
        HttpClient().close();
        expect(surrounding.creations, 4);
      }, surrounding);
    });
  });

  group('LocalLibraryController proxy persistence & Settings UI', () {
    test(
      'LocalLibraryController persists NetworkProxyPrefs across reopen',
      () async {
        final root = Directory.systemTemp.createTempSync('sone_proxy_db_');
        addTearDown(() => root.deleteSync(recursive: true));
        final dbPath = '${root.path}/library.sqlite';

        final first = LocalLibraryController.openSync(databasePath: dbPath);
        const saved = NetworkProxyPrefs(
          enabled: true,
          type: NetworkProxyType.http,
          host: '10.0.0.2',
          port: 8888,
          username: 'u',
          password: 'p',
        );
        await first.setNetworkProxyPrefs(saved);
        await first.close();

        final reopened = LocalLibraryController.openSync(databasePath: dbPath);
        addTearDown(reopened.close);
        expect(reopened.networkProxyPrefs, saved);
      },
    );

    testWidgets('SettingsView configures, checks connection, and saves proxy', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final playback = PlaybackController(_FakeAudioEngine());
      final model = ShellController(playback: playback);
      addTearDown(() {
        model.dispose();
        unawaited(playback.dispose());
      });
      final checker = _FakeProxyChecker();

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('en'),
          home: Scaffold(
            body: SettingsView(
              model: model,
              compact: false,
              proxyChecker: checker,
            ),
          ),
        ),
      );

      final proxyRow = find.byKey(const ValueKey('settings-proxy-row'));
      await tester.ensureVisible(proxyRow);
      await tester.pump();
      await tester.tap(
        find.descendant(of: proxyRow, matching: find.byType(InkWell)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      await tester.tap(
        find.byKey(const ValueKey('proxy-dialog-enabled-switch')),
      );
      await tester.pump();

      await tester.tap(find.byKey(const ValueKey('proxy-type-http')));
      await tester.pump();
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('proxy-port-field')))
            .controller
            ?.text,
        '8080',
      );

      await tester.enterText(
        find.byKey(const ValueKey('proxy-host-field')),
        '127.0.0.1',
      );
      await tester.enterText(
        find.byKey(const ValueKey('proxy-username-field')),
        'alice',
      );
      await tester.enterText(
        find.byKey(const ValueKey('proxy-password-field')),
        'secret',
      );

      await tester.tap(find.byKey(const ValueKey('proxy-check-button')));
      await tester.pump();
      await tester.pump();

      expect(checker.lastChecked?.type, NetworkProxyType.http);
      expect(checker.lastChecked?.username, 'alice');
      expect(checker.lastChecked?.password, 'secret');
      expect(find.text('Proxy is alive · 42 ms'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('proxy-save-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(
        model.networkProxy.value,
        const NetworkProxyPrefs(
          enabled: true,
          type: NetworkProxyType.http,
          host: '127.0.0.1',
          port: 8080,
          username: 'alice',
          password: 'secret',
        ),
      );
      expect(
        find.byKey(const ValueKey('settings-proxy-switch')),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });
}

Future<void> _withProxy(
  Future<void> Function(Socket) serve,
  Future<void> Function(int) use,
) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(server.close);
  final port = server.port;
  await Future.wait([
    server.first.then((socket) {
      addTearDown(socket.destroy);
      return serve(socket);
    }),
    use(port),
  ], eagerError: true);
}

Future<void> _acceptDiscoverySocksTunnel(
  Socket socket,
  _FrameReader reader, {
  required int port,
}) async {
  final request = await reader.readExact(5);
  expect(request.sublist(0, 4), [5, 1, 0, 3]);
  expect(
    utf8.decode(await reader.readExact(request.last)),
    'discovery.invalid',
  );
  expect(await reader.readExact(2), [port >> 8, port & 0xff]);
  socket.add([5, 0, 0, 1, 127, 0, 0, 1, 0, 0]);
  await socket.flush();
}

void _respondOk(Socket socket) =>
    socket.write('HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok');

final class _CountingHttpOverrides extends HttpOverrides {
  int creations = 0;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    ++creations;
    return super.createHttpClient(context);
  }
}

// Local test fixture only, not a credential used outside this loopback server.
const _testPrivateKey = '''
-----BEGIN PRIVATE KEY-----
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgZS+Bu9hIuZRnLFpt
HokQV5nvXsGIM2u7qqxrvjKQ22KhRANCAAQdhuG9CkjX7TYQDWO8SgUbJy0msiln
IHxgZ1yT4yfsRmFbWP1Wf4CA6ZHRZZU1QfVVuSB8+jp7IXZAkUcLp7z6
-----END PRIVATE KEY-----
''';

const _testCertificate = '''
-----BEGIN CERTIFICATE-----
MIIBVjCB/qADAgECAgEBMAoGCCqGSM49BAMCMBwxGjAYBgNVBAMMEWRpc2NvdmVy
eS5pbnZhbGlkMB4XDTIwMDEwMTAwMDAwMFoXDTQ2MDEwMTAwMDAwMFowHDEaMBgG
A1UEAwwRZGlzY292ZXJ5LmludmFsaWQwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNC
AAQdhuG9CkjX7TYQDWO8SgUbJy0msilnIHxgZ1yT4yfsRmFbWP1Wf4CA6ZHRZZU1
QfVVuSB8+jp7IXZAkUcLp7z6ozEwLzAcBgNVHREEFTATghFkaXNjb3ZlcnkuaW52
YWxpZDAPBgNVHRMBAf8EBTADAQH/MAoGCCqGSM49BAMCA0cAMEQCIElb6AcFmXKL
IJzo/xBN1ewYTw9RVxxhZgXX1/1NWCj6AiBB/u2VtVahQopJLhpfmda3ZDgOizET
e+0Iiyv9tXjtNw==
-----END CERTIFICATE-----
''';

final class _FrameReader {
  _FrameReader(Stream<Uint8List> stream)
    : _it = StreamIterator<Uint8List>(stream);

  final StreamIterator<Uint8List> _it;
  Uint8List _chunk = Uint8List(0);
  int _offset = 0;

  Future<int?> readByte() async {
    while (_offset >= _chunk.length) {
      if (!await _it.moveNext()) return null;
      _chunk = _it.current;
      _offset = 0;
    }
    return _chunk[_offset++];
  }

  Future<List<String>> readHttpHead() async {
    final headers = <String>[];
    final line = <int>[];
    while (true) {
      final byte = await readByte();
      if (byte == null) throw StateError('Unexpected HTTP EOF');
      if (byte == 0x0a) {
        if (line.isEmpty) return headers;
        final decoded = utf8.decode(line);
        final colon = headers.isEmpty ? -1 : decoded.indexOf(':');
        headers.add(
          colon <= 0
              ? decoded
              : '${decoded.substring(0, colon).toLowerCase()}${decoded.substring(colon)}',
        );
        line.clear();
      } else if (byte != 0x0d) {
        line.add(byte);
      }
    }
  }

  Future<List<int>> readExact(int count) async {
    final out = Uint8List(count);
    for (var i = 0; i < count; i++) {
      final byte = await readByte();
      if (byte == null) throw StateError('Unexpected EOF');
      out[i] = byte;
    }
    return out;
  }
}

final class _FakeProxyChecker implements NetworkProxyChecker {
  NetworkProxyPrefs? lastChecked;

  @override
  Future<ProxyCheckResult> check(
    NetworkProxyPrefs prefs, {
    Duration timeout = const Duration(seconds: 7),
  }) async {
    lastChecked = prefs;
    return const ProxyCheckResult(
      ok: true,
      latency: Duration(milliseconds: 42),
    );
  }
}

final class _FakeAudioEngine implements AudioEngine {
  final _events = StreamController<AudioEvent>.broadcast(sync: true);

  @override
  Stream<AudioEvent> get events => _events.stream;

  @override
  Future<AudioProgress?> open(String localPath, int session) async =>
      AudioProgress(session, Duration.zero, const Duration(minutes: 3), true);

  @override
  Future<void> play() async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> stop() async {}

  @override
  Future<Duration?> seek(Duration position) async => position;

  @override
  Future<void> setVolume(double volume) async {}

  @override
  void cancelPending() {}

  @override
  Future<void> dispose() => _events.close();
}
