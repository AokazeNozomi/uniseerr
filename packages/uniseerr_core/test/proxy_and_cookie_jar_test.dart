import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:test/test.dart';
import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

void main() {
  group('ExtensionCookieJar.cookiesForHost', () {
    test('returns unmodifiable non-expired cookies filtered by secure flag and isolated per host', () {
      final baseTime = DateTime.utc(2026, 6, 1, 12, 0, 0);
      final jar = ExtensionCookieJar();

      jar.recordSetCookies('Example.COM', const <String>[
        'sid=abc123; Max-Age=60; HttpOnly',
        'sec=topsecret; Secure; Max-Age=60',
        'short=bye; Max-Age=5',
      ], now: baseTime);
      jar.recordSetCookies('other.example.com', const <String>[
        'sid=other',
      ], now: baseTime);

      final httpCookies = jar.cookiesForHost(
        'example.com',
        isHttps: false,
        now: baseTime,
      );
      expect(httpCookies, <String, String>{'sid': 'abc123', 'short': 'bye'});
      expect(() => httpCookies['injected'] = 'nope', throwsUnsupportedError);
      expect(
        jar.headerForHost('example.com', isHttps: false, now: baseTime),
        'sid=abc123; short=bye',
      );

      final httpsCookies = jar.cookiesForHost(
        'example.com',
        isHttps: true,
        now: baseTime,
      );
      expect(httpsCookies, <String, String>{
        'sid': 'abc123',
        'sec': 'topsecret',
        'short': 'bye',
      });

      final later = baseTime.add(const Duration(seconds: 10));
      final afterExpiry = jar.cookiesForHost(
        'example.com',
        isHttps: true,
        now: later,
      );
      expect(afterExpiry, <String, String>{
        'sid': 'abc123',
        'sec': 'topsecret',
      });
      expect(
        jar.cookiesForHost('other.example.com', isHttps: false, now: later),
        <String, String>{'sid': 'other'},
      );
      expect(
        jar.cookiesForHost('missing.example.com', isHttps: true, now: later),
        isEmpty,
      );
      expect(
        jar.headerForHost('missing.example.com', isHttps: true, now: later),
        isNull,
      );

      // Re-reading after all cookies expire purges the host cleanly.
      final muchLater = baseTime.add(const Duration(seconds: 120));
      expect(
        jar.cookiesForHost('example.com', isHttps: true, now: muchLater),
        isEmpty,
      );
    });

    test('supports allowlisted Domain= scoping, host-only override, rejection, and expiry', () {
      final baseTime = DateTime.utc(2026, 6, 1, 12, 0, 0);
      final jar = ExtensionCookieJar(
        allowedHosts: const <String>[
          'login.dlsite.com',
          'play.dlsite.com',
          'www.dlsite.com',
        ],
      );

      jar.recordSetCookies('login.dlsite.com', const <String>[
        'sid=domain-sid; Domain=.dlsite.com; Secure; Path=/; Max-Age=60',
        'pref=broad; Domain=.dlsite.com; Path=/; Max-Age=60',
        'bad_psl=1; Domain=.co.jp; Path=/',
        'bad_other=1; Domain=other.com; Path=/',
        'bad_ip=1; Domain=127.0.0.1; Path=/',
        'bad_tld=1; Domain=com; Path=/',
        'bad_dot=1; Domain=dlsite.com.; Path=/',
        'host_only=login-val; Path=/; Max-Age=60',
      ], now: baseTime);

      // Unlisted host receives nothing and cannot store cookies.
      jar.recordSetCookies('unlisted.dlsite.com', const <String>[
        'sneaky=nope; Domain=.dlsite.com; Path=/',
      ], now: baseTime);
      expect(
        jar.cookiesForHost('unlisted.dlsite.com', isHttps: true, now: baseTime),
        isEmpty,
      );

      // Valid Domain=.dlsite.com cookie is shared to allowlisted sibling hosts.
      expect(
        jar.cookiesForHost('play.dlsite.com', isHttps: true, now: baseTime),
        <String, String>{'sid': 'domain-sid', 'pref': 'broad'},
      );
      expect(
        jar.cookiesForHost('www.dlsite.com', isHttps: true, now: baseTime),
        <String, String>{'sid': 'domain-sid', 'pref': 'broad'},
      );
      // Secure domain cookie is omitted over plain HTTP.
      expect(
        jar.cookiesForHost('play.dlsite.com', isHttps: false, now: baseTime),
        <String, String>{'pref': 'broad'},
      );

      // Host-only cookie overrides domain cookie with the same name.
      jar.recordSetCookies('play.dlsite.com', const <String>[
        'pref=host-override; Path=/; Max-Age=60',
      ], now: baseTime);
      expect(
        jar.cookiesForHost('play.dlsite.com', isHttps: true, now: baseTime),
        <String, String>{'sid': 'domain-sid', 'pref': 'host-override'},
      );
      expect(
        jar.cookiesForHost('www.dlsite.com', isHttps: true, now: baseTime),
        <String, String>{'sid': 'domain-sid', 'pref': 'broad'},
      );

      // Max-Age<=0 removes domain cookie for all hosts.
      jar.recordSetCookies('www.dlsite.com', const <String>[
        'sid=; Domain=.dlsite.com; Max-Age=0; Path=/',
      ], now: baseTime);
      expect(
        jar.cookiesForHost('play.dlsite.com', isHttps: true, now: baseTime),
        <String, String>{'pref': 'host-override'},
      );
      expect(
        jar.cookiesForHost('www.dlsite.com', isHttps: true, now: baseTime),
        <String, String>{'pref': 'broad'},
      );

      // Expiry purges domain cookie.
      final afterExpiry = baseTime.add(const Duration(seconds: 61));
      expect(
        jar.cookiesForHost('www.dlsite.com', isHttps: true, now: afterExpiry),
        isEmpty,
      );
    });
  });

  group('ConfiguredProxyHttpClient', () {
    test('rejects invalid constructor arguments', () {
      expect(
        () => ConfiguredProxyHttpClient(
          proxyUri: Uri.parse('ftp://proxy.example.com:21'),
        ),
        throwsArgumentError,
      );
      expect(
        () => ConfiguredProxyHttpClient(proxyUri: Uri.parse('http://:8888')),
        throwsArgumentError,
      );
      expect(
        () => ConfiguredProxyHttpClient(
          proxyUri: Uri.parse('http://proxy.example.com:8888'),
          maxResponseBytes: 0,
        ),
        throwsArgumentError,
      );
      expect(
        () => ConfiguredProxyHttpClient(
          proxyUri: Uri.parse('http://proxy.example.com:8888'),
          timeout: Duration.zero,
        ),
        throwsArgumentError,
      );
    });

    test('allowPrivateProxyHost: false rejects RFC1918, loopback, and single-label proxy hosts without connecting', () async {
      for (final proxyUrl in <String>[
        'http://10.0.0.5:8888',
        'http://172.22.0.6:8888',
        'http://127.0.0.1:8888',
        'http://gluetun-jp:8888',
      ]) {
        var connected = false;
        final client = ConfiguredProxyHttpClient(
          proxyUri: Uri.parse(proxyUrl),
          dnsLookup: (host) async {
            if (host == 'example.com') {
              return <InternetAddress>[InternetAddress('93.184.216.34')];
            }
            return <InternetAddress>[InternetAddress('172.22.0.6')];
          },
          socketConnector: (address, port, {timeout}) async {
            connected = true;
            throw const SocketException('must not connect');
          },
        );
        addTearDown(client.close);

        await expectLater(
          client.send(http.Request('GET', Uri.parse('http://example.com/ok'))),
          throwsA(isA<ForbiddenError>()),
          reason: 'Expected proxy "$proxyUrl" to be rejected',
        );
        expect(
          connected,
          isFalse,
          reason: 'Must not open socket for $proxyUrl',
        );
      }

      // Public proxy hostname that DNS-resolves to RFC1918 must also fail.
      var connectedDns = false;
      final dnsClient = ConfiguredProxyHttpClient(
        proxyUri: Uri.parse('http://proxy.example.com:8888'),
        dnsLookup: (host) async {
          if (host == 'example.com') {
            return <InternetAddress>[InternetAddress('93.184.216.34')];
          }
          return <InternetAddress>[InternetAddress('10.0.0.5')];
        },
        socketConnector: (address, port, {timeout}) async {
          connectedDns = true;
          throw const SocketException('must not connect');
        },
      );
      addTearDown(dnsClient.close);

      await expectLater(
        dnsClient.send(http.Request('GET', Uri.parse('http://example.com/ok'))),
        throwsA(isA<ForbiddenError>()),
      );
      expect(connectedDns, isFalse);
    });

    test('allowPrivateProxyHost: true permits Docker sidecar proxy for public target and preserves Set-Cookie headers', () async {
      final proxyServer = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() => proxyServer.close(force: true));

      final observedTargetUrls = <String>[];
      proxyServer.listen((request) async {
        observedTargetUrls.add(request.uri.toString());
        if (request.uri.path == '/redirect') {
          request.response.statusCode = HttpStatus.found;
          request.response.headers.set(
            HttpHeaders.locationHeader,
            'http://example.com/final',
          );
          await request.response.close();
          return;
        }
        request.response.headers.add(
          HttpHeaders.setCookieHeader,
          'session=xyz; Expires=Wed, 21 Oct 2099 07:28:00 GMT; Path=/',
        );
        request.response.headers.add(
          HttpHeaders.setCookieHeader,
          'region=jp; Expires=Thu, 22 Oct 2099 07:28:00 GMT; Path=/',
        );
        request.response.write('proxied-ok');
        await request.response.close();
      });

      InternetAddress? connectedAddress;
      int? connectedPort;
      final client = ConfiguredProxyHttpClient(
        proxyUri: Uri.parse('http://gluetun-jp:${proxyServer.port}'),
        allowPrivateProxyHost: true,
        dnsLookup: (host) async {
          if (host == 'gluetun-jp') {
            return <InternetAddress>[InternetAddress('172.22.0.6')];
          }
          if (host == 'example.com') {
            return <InternetAddress>[InternetAddress('93.184.216.34')];
          }
          throw SocketException('unexpected lookup: $host');
        },
        socketConnector: (address, port, {timeout}) {
          connectedAddress = address;
          connectedPort = port;
          // Connect the verified sidecar socket call to our local test proxy.
          return Socket.connect(
            InternetAddress.loopbackIPv4,
            proxyServer.port,
            timeout: timeout,
          );
        },
      );
      addTearDown(client.close);

      final streamed = await client.send(
        http.Request('GET', Uri.parse('http://example.com/cookies')),
      );
      expect(connectedAddress?.address, '172.22.0.6');
      expect(connectedPort, proxyServer.port);
      expect(streamed.statusCode, 200);
      expect(streamed, isA<MultiHeaderStreamedResponse>());
      final rawCookies =
          (streamed as MultiHeaderStreamedResponse).rawHeaders['set-cookie'];
      expect(rawCookies, hasLength(2));
      expect(rawCookies![0], contains('Wed, 21 Oct 2099'));
      expect(rawCookies[1], contains('Thu, 22 Oct 2099'));
      expect(await streamed.stream.bytesToString(), 'proxied-ok');
      expect(observedTargetUrls, <String>['http://example.com/cookies']);

      // Must not auto-follow redirects.
      final redirectResponse = await client.send(
        http.Request('GET', Uri.parse('http://example.com/redirect')),
      );
      expect(redirectResponse.statusCode, 302);
      expect(redirectResponse.headers['location'], 'http://example.com/final');
      await redirectResponse.stream.drain<void>();
    });

    test('allowPrivateProxyHost: true STILL blocks non-public target IP literals, DNS targets, and internal domains', () async {
      var proxyConnectCount = 0;
      final client = ConfiguredProxyHttpClient(
        proxyUri: Uri.parse('http://gluetun-jp:8888'),
        allowPrivateProxyHost: true,
        dnsLookup: (host) async {
          if (host == 'gluetun-jp') {
            return <InternetAddress>[InternetAddress('172.22.0.6')];
          }
          if (host == 'rebind.example.com') {
            return <InternetAddress>[InternetAddress('10.20.30.40')];
          }
          if (host == 'mixed.example.com') {
            return <InternetAddress>[
              InternetAddress('93.184.216.34'),
              InternetAddress('169.254.169.254'),
            ];
          }
          if (host == 'cgnat.example.com') {
            return <InternetAddress>[InternetAddress('100.64.0.10')];
          }
          return <InternetAddress>[InternetAddress('93.184.216.34')];
        },
        socketConnector: (address, port, {timeout}) async {
          proxyConnectCount += 1;
          throw const SocketException('must not connect to proxy');
        },
      );
      addTearDown(client.close);

      for (final blockedUrl in <String>[
        'http://127.0.0.1/admin',
        'http://10.0.0.1/secret',
        'http://172.16.0.5/secret',
        'http://192.168.1.1/router',
        'http://169.254.169.254/latest/meta-data/',
        'http://100.64.0.1/tailnet',
        'http://[::1]/loopback',
        'http://[::ffff:127.0.0.1]/mapped',
        'http://[fd00::1]/ula',
        'http://internal-service/api',
        'http://metadata.internal/latest',
        'http://printer.local/status',
        'http://rebind.example.com/data',
        'http://mixed.example.com/data',
        'http://cgnat.example.com/data',
      ]) {
        await expectLater(
          client.send(http.Request('GET', Uri.parse(blockedUrl))),
          throwsA(isA<ForbiddenError>()),
          reason: 'Expected target "$blockedUrl" to be blocked',
        );
      }
      expect(proxyConnectCount, 0);
    });

    test('enforces httpsOnly, allowedHosts, exactHostOnly, and maxResponseBytes when proxied', () async {
      final proxyServer = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() => proxyServer.close(force: true));

      proxyServer.listen((request) async {
        if (request.uri.path == '/declared-big') {
          final payload = List<int>.filled(64, 0x41);
          request.response.contentLength = payload.length;
          request.response.add(payload);
          await request.response.close();
          return;
        }
        if (request.uri.path == '/chunked-big') {
          request.response.headers.chunkedTransferEncoding = true;
          request.response.add(List<int>.filled(16, 0x42));
          request.response.add(List<int>.filled(16, 0x43));
          await request.response.close();
          return;
        }
        request.response.write('ok');
        await request.response.close();
      });

      final client = ConfiguredProxyHttpClient(
        proxyUri: Uri.parse('http://127.0.0.1:${proxyServer.port}'),
        allowPrivateProxyHost: true,
        httpsOnly: true,
        allowedHosts: const <String>{'api.example.com'},
        exactHostOnly: true,
        maxResponseBytes: 24,
        dnsLookup: (host) async => <InternetAddress>[
          InternetAddress('93.184.216.34'),
        ],
      );
      addTearDown(client.close);

      await expectLater(
        client.send(http.Request('GET', Uri.parse('http://api.example.com/x'))),
        throwsA(isA<ForbiddenError>()),
      );
      await expectLater(
        client.send(
          http.Request('GET', Uri.parse('https://sub.api.example.com/x')),
        ),
        throwsA(isA<ForbiddenError>()),
      );
      await expectLater(
        client.send(
          http.Request('GET', Uri.parse('https://other.example.com/x')),
        ),
        throwsA(isA<ForbiddenError>()),
      );

      final httpSizeClient = ConfiguredProxyHttpClient(
        proxyUri: Uri.parse('http://127.0.0.1:${proxyServer.port}'),
        allowPrivateProxyHost: true,
        allowedHosts: const <String>{'example.com'},
        maxResponseBytes: 24,
        dnsLookup: (host) async => <InternetAddress>[
          InternetAddress('93.184.216.34'),
        ],
      );
      addTearDown(httpSizeClient.close);

      await expectLater(
        httpSizeClient.send(
          http.Request('GET', Uri.parse('http://example.com/declared-big')),
        ),
        throwsA(
          isA<UpstreamError>().having(
            (e) => e.code,
            'code',
            'response_size_exceeded',
          ),
        ),
      );

      final chunkedResponse = await httpSizeClient.send(
        http.Request('GET', Uri.parse('http://example.com/chunked-big')),
      );
      await expectLater(
        chunkedResponse.stream.toBytes(),
        throwsA(
          isA<UpstreamError>().having(
            (e) => e.code,
            'code',
            'response_size_exceeded',
          ),
        ),
      );
    });

    test('sendWithResolvedHosts fails closed on non-public target or proxy addresses', () async {
      var connected = false;
      final client = ConfiguredProxyHttpClient(
        proxyUri: Uri.parse('http://proxy.example.com:8888'),
        allowPrivateProxyHost: false,
        socketConnector: (address, port, {timeout}) async {
          connected = true;
          throw const SocketException('must not connect');
        },
      );
      addTearDown(client.close);

      for (final badTarget in <String>[
        '10.0.0.5',
        '127.0.0.1',
        '::ffff:127.0.0.1',
      ]) {
        await expectLater(
          client.sendWithResolvedHosts(
            http.Request('GET', Uri.parse('http://example.com/ok')),
            targetAddresses: <InternetAddress>[InternetAddress(badTarget)],
            proxyAddresses: <InternetAddress>[InternetAddress('93.184.216.34')],
          ),
          throwsA(isA<ForbiddenError>()),
          reason: 'Expected target address "$badTarget" to be rejected',
        );
      }

      for (final badProxy in <String>[
        '10.0.0.5',
        '127.0.0.1',
        '::ffff:10.0.0.5',
      ]) {
        await expectLater(
          client.sendWithResolvedHosts(
            http.Request('GET', Uri.parse('http://example.com/ok')),
            targetAddresses: <InternetAddress>[
              InternetAddress('93.184.216.34'),
            ],
            proxyAddresses: <InternetAddress>[InternetAddress(badProxy)],
          ),
          throwsA(isA<ForbiddenError>()),
          reason: 'Expected proxy address "$badProxy" to be rejected',
        );
      }

      expect(connected, isFalse);
    });
  });

  group('OutboundHttpExecutor allowPrivateProxyHost', () {
    test('defaults to false and allows private proxy hop only when explicitly enabled', () async {
      var proxyHits = 0;
      final defaultExecutor = OutboundHttpExecutor(
        jpProxyUri: Uri.parse('http://proxy.example.com:8888'),
        proxyClient: _StubHttpClient((_) async {
          proxyHits += 1;
          return http.StreamedResponse(
            http.ByteStream.fromBytes(utf8.encode('ok')),
            200,
          );
        }),
        dnsLookup: (host) async {
          if (host == 'proxy.example.com') {
            return <InternetAddress>[InternetAddress('10.0.0.5')];
          }
          return <InternetAddress>[InternetAddress('93.184.216.34')];
        },
      );
      addTearDown(defaultExecutor.close);

      await expectLater(
        defaultExecutor.execute(
          url: 'https://target.example.com/item',
          allowedHosts: const <String>['target.example.com'],
          jpProxyPolicy: JpProxyPolicy.always,
          maxBytes: 1024,
        ),
        throwsA(isA<ForbiddenError>()),
      );
      expect(proxyHits, 0);

      final sidecarExecutor = OutboundHttpExecutor(
        jpProxyUri: Uri.parse('http://gluetun-jp:8888'),
        allowPrivateProxyHost: true,
        proxyClient: _StubHttpClient((_) async {
          proxyHits += 1;
          return http.StreamedResponse(
            http.ByteStream.fromBytes(utf8.encode('via-sidecar')),
            200,
          );
        }),
        dnsLookup: (host) async {
          if (host == 'gluetun-jp') {
            return <InternetAddress>[InternetAddress('172.22.0.6')];
          }
          if (host == 'private-target.example.com') {
            return <InternetAddress>[InternetAddress('10.0.0.8')];
          }
          return <InternetAddress>[InternetAddress('93.184.216.34')];
        },
      );
      addTearDown(sidecarExecutor.close);

      final ok = await sidecarExecutor.execute(
        url: 'https://target.example.com/item',
        allowedHosts: const <String>['target.example.com'],
        jpProxyPolicy: JpProxyPolicy.always,
        maxBytes: 1024,
      );
      expect(ok.statusCode, 200);
      expect(utf8.decode(ok.bodyBytes), 'via-sidecar');
      expect(proxyHits, 1);

      await expectLater(
        sidecarExecutor.execute(
          url: 'https://private-target.example.com/item',
          allowedHosts: const <String>['private-target.example.com'],
          jpProxyPolicy: JpProxyPolicy.always,
          maxBytes: 1024,
        ),
        throwsA(isA<ForbiddenError>()),
      );
      expect(proxyHits, 1);
    });

    test('resolves proxy and target hosts only once per hop with owned ConfiguredProxyHttpClient', () async {
      final proxyServer = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() => proxyServer.close(force: true));
      proxyServer.listen((request) async {
        request.response.write('once');
        await request.response.close();
      });

      final dnsCounts = <String, int>{};
      final executor = OutboundHttpExecutor(
        jpProxyUri: Uri.parse('http://proxy.example.com:${proxyServer.port}'),
        dnsLookup: (host) async {
          dnsCounts[host] = (dnsCounts[host] ?? 0) + 1;
          return <InternetAddress>[InternetAddress('93.184.216.34')];
        },
        socketConnector: (address, port, {timeout}) {
          return Socket.connect(
            InternetAddress.loopbackIPv4,
            proxyServer.port,
            timeout: timeout,
          );
        },
      );
      addTearDown(executor.close);

      final result = await executor.execute(
        url: 'http://target.example.com/resource',
        allowedHosts: const <String>['target.example.com'],
        jpProxyPolicy: JpProxyPolicy.always,
        maxBytes: 1024,
      );
      expect(result.statusCode, 200);
      expect(utf8.decode(result.bodyBytes), 'once');
      expect(dnsCounts['proxy.example.com'], 1);
      expect(dnsCounts['target.example.com'], 1);
    });
  });
}

final class _StubHttpClient extends http.BaseClient {
  _StubHttpClient(this._handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest request)
  _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _handler(request);
}
