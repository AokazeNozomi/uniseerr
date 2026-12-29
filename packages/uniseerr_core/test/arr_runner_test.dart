import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/arr_server.dart'
    show
        ArrRunnerRpcTransport,
        ArrServerConfig,
        ArrServerIntegrations,
        AuthMode,
        AuthRepository,
        RemotePathMapping;
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';

void main() {
  group('host_policy & url_policy IPv6 and port handling', () {
    test('accepts public IPv6 literals (bracketed and unbracketed) and rejects non-public/port/zone variants', () {
      const publicIpv6 = '2606:2800:220:1:248:1893:25c8:1946';
      final normalized = normalizeAllowedHosts(<String>[
        'Example.COM.',
        publicIpv6,
        '[$publicIpv6]',
        '*.cdn.example.com',
      ]);
      expect(normalized, <String>[
        'example.com',
        publicIpv6,
        '*.cdn.example.com',
      ]);
      expect(isHostAllowedByPatterns('[$publicIpv6]', normalized), isTrue);
      expect(isHostAllowedByPatterns(publicIpv6, normalized), isTrue);
      expect(
        isHostAllowedByPatterns('img.cdn.example.com', normalized),
        isTrue,
      );
      expect(isHostAllowedByPatterns('notexample.com', normalized), isFalse);

      final canonical = canonicalizeAllowedHosts(<String>[
        '',
        '  ',
        'z.example.com',
        '[$publicIpv6]',
        'a.example.com',
      ]);
      expect(canonical, <String>[publicIpv6, 'a.example.com', 'z.example.com']);

      for (final invalid in <String>[
        '::1',
        '[::1]',
        'fe80::1',
        'fd00::1',
        '::ffff:127.0.0.1',
        '$publicIpv6%eth0',
        'example.com:443',
        '1.1.1.1:8080',
        '[$publicIpv6]:443',
        'localhost',
        '*.local',
        '*',
        'bad/path.example.com',
        'bad\\path.example.com',
        'user@example.com',
        'bad\n.example.com',
      ]) {
        expect(
          () => normalizeAllowedHosts(<String>[invalid]),
          throwsA(isA<ValidationError>()),
          reason: 'Should reject "$invalid"',
        );
      }

      for (final badProxy in <String>[
        'http://127.0.0.1.:8080',
        'http://127.1:8080',
        'http://0177.0.0.1:8080',
        'http://0x7f.0.0.1:8080',
        'http://1.1.1.1.:8080',
      ]) {
        expect(
          () => validateProxyUri(badProxy),
          throwsA(isA<ForbiddenError>()),
          reason: 'validateProxyUri should reject "$badProxy"',
        );
      }

      for (final badSyntaxProxy in <String>[
        'http://proxy.example.com:8080/ with space',
        r'http://proxy.example.com:8080\path',
      ]) {
        expect(
          () => validateProxyUri(badSyntaxProxy),
          throwsA(isA<ValidationError>()),
          reason: 'validateProxyUri should reject "$badSyntaxProxy"',
        );
      }
    });
  });

  group('OutboundHttpExecutor validation', () {
    test(
      'rejects invalid HTTP methods and unsafe redirect locations',
      () async {
        final mockClient = MockClient((request) async {
          if (request.url.path == '/crlf') {
            return http.Response(
              '',
              302,
              headers: <String, String>{
                'location': 'https://example.com/ok\r\nX-Test: 1',
              },
            );
          }
          if (request.url.path == '/backslash') {
            return http.Response(
              '',
              302,
              headers: <String, String>{
                'location': r'https://example.com\evil',
              },
            );
          }
          return http.Response('ok', 200);
        });

        final executor = OutboundHttpExecutor(directClient: mockClient);
        addTearDown(executor.close);

        for (final badMethod in <String>[
          '',
          '   ',
          'GET POST',
          'GET\r\nX: 1',
        ]) {
          await expectLater(
            executor.execute(
              url: 'https://example.com/ok',
              method: badMethod,
              allowedHosts: const <String>['example.com'],
              jpProxyPolicy: JpProxyPolicy.never,
              maxBytes: 1024,
            ),
            throwsA(isA<ValidationError>()),
            reason: 'Should reject HTTP method "$badMethod"',
          );
        }

        await expectLater(
          executor.execute(
            url: 'https://example.com/crlf',
            allowedHosts: const <String>['example.com'],
            jpProxyPolicy: JpProxyPolicy.never,
            maxBytes: 1024,
          ),
          throwsA(isA<ForbiddenError>()),
        );
        await expectLater(
          executor.execute(
            url: 'https://example.com/backslash',
            allowedHosts: const <String>['example.com'],
            jpProxyPolicy: JpProxyPolicy.never,
            maxBytes: 1024,
          ),
          throwsA(isA<ForbiddenError>()),
        );
      },
    );

    test('returns 3xx directly when followRedirects is false', () async {
      var requests = 0;
      final mockClient = MockClient((request) async {
        requests += 1;
        if (request.url.path == '/redirect') {
          return http.Response(
            'redirecting',
            302,
            headers: const <String, String>{
              'location': 'https://example.com/final',
            },
          );
        }
        return http.Response('arrived', 200);
      });
      final executor = OutboundHttpExecutor(directClient: mockClient);
      addTearDown(executor.close);

      final response = await executor.execute(
        url: 'https://example.com/redirect',
        allowedHosts: const <String>['example.com'],
        jpProxyPolicy: JpProxyPolicy.never,
        maxBytes: 1024,
        followRedirects: false,
      );
      expect(response.statusCode, 302);
      expect(response.finalUrl, 'https://example.com/redirect');
      expect(response.headers['location'], 'https://example.com/final');
      expect(requests, 1);

      final followed = await executor.execute(
        url: 'https://example.com/redirect',
        allowedHosts: const <String>['example.com'],
        jpProxyPolicy: JpProxyPolicy.never,
        maxBytes: 1024,
      );
      expect(followed.statusCode, 200);
      expect(followed.finalUrl, 'https://example.com/final');
      expect(requests, 3);
    });

    test('drains late responses after send timeout and masks cancel errors on body limit', () async {
      final lateResponseGate = Completer<void>();
      final lateCancelledCompleter = Completer<void>();
      final lateController = StreamController<List<int>>(
        onCancel: () {
          if (!lateCancelledCompleter.isCompleted) {
            lateCancelledCompleter.complete();
          }
        },
      );
      addTearDown(() async {
        if (!lateResponseGate.isCompleted) {
          lateResponseGate.complete();
        }
        await lateController.close();
      });
      final lateClient = _CallbackClient((_) async {
        await lateResponseGate.future;
        return http.StreamedResponse(
          http.ByteStream(lateController.stream),
          200,
        );
      });
      final timeoutExecutor = OutboundHttpExecutor(
        directClient: lateClient,
        timeout: const Duration(milliseconds: 20),
      );
      addTearDown(timeoutExecutor.close);
      await expectLater(
        timeoutExecutor.execute(
          url: 'https://example.com/slow',
          allowedHosts: const <String>['example.com'],
          jpProxyPolicy: JpProxyPolicy.never,
          maxBytes: 1024,
        ),
        throwsA(isA<UpstreamError>()),
      );
      lateResponseGate.complete();
      await lateCancelledCompleter.future.timeout(const Duration(seconds: 5));

      final cancelErrorController = StreamController<List<int>>(
        onCancel: () => throw StateError('cancel failed'),
      );
      addTearDown(
        () => cancelErrorController.close().catchError((Object _) {}),
      );
      cancelErrorController.add(List<int>.filled(64, 0x41));
      final cancelErrorClient = _CallbackClient((_) async {
        return http.StreamedResponse(
          http.ByteStream(cancelErrorController.stream),
          200,
        );
      });
      final sizeExecutor = OutboundHttpExecutor(
        directClient: cancelErrorClient,
      );
      addTearDown(sizeExecutor.close);
      await expectLater(
        sizeExecutor.execute(
          url: 'https://example.com/big',
          allowedHosts: const <String>['example.com'],
          jpProxyPolicy: JpProxyPolicy.never,
          maxBytes: 16,
        ),
        throwsA(
          isA<UpstreamError>().having(
            (error) => error.message,
            'message',
            contains('maximum allowed size'),
          ),
        ),
      );
    });
  });

  group('zip_preflight & bounded extraction', () {
    test('rejects encrypted, non-regular POSIX mode, and duplicate case-insensitive entries', () {
      expect(
        () => preflightZipCentralDirectory(
          _buildSyntheticZip(<_ZipSpec>[
            const _ZipSpec(
              filename: 'secret.txt',
              payload: <int>[1, 2],
              uncompressedSize: 2,
              generalPurposeBitFlag: 0x1,
            ),
          ]),
          maxEntries: 10,
          maxUncompressedBytes: 1024,
        ),
        throwsA(isA<ForbiddenError>()),
      );

      expect(
        () => preflightZipCentralDirectory(
          _buildSyntheticZip(<_ZipSpec>[
            const _ZipSpec(
              filename: 'strong_secret.txt',
              payload: <int>[1, 2],
              uncompressedSize: 2,
              generalPurposeBitFlag: 0x40,
            ),
          ]),
          maxEntries: 10,
          maxUncompressedBytes: 1024,
        ),
        throwsA(isA<ForbiddenError>()),
      );

      expect(
        () => preflightZipCentralDirectory(
          _buildSyntheticZip(<_ZipSpec>[
            const _ZipSpec(
              filename: 'fifo',
              payload: <int>[],
              uncompressedSize: 0,
              externalFileAttributes: 0x11A40000,
            ),
          ]),
          maxEntries: 10,
          maxUncompressedBytes: 1024,
        ),
        throwsA(isA<ForbiddenError>()),
      );

      expect(
        () => preflightZipCentralDirectory(
          _buildSyntheticZip(<_ZipSpec>[
            const _ZipSpec(
              filename: 'Manifest.json',
              payload: <int>[1],
              uncompressedSize: 1,
            ),
            const _ZipSpec(
              filename: 'manifest.json',
              payload: <int>[2],
              uncompressedSize: 1,
            ),
          ]),
          maxEntries: 10,
          maxUncompressedBytes: 1024,
        ),
        throwsA(isA<ValidationError>()),
      );

      // Non-Unix versionMadeBy cannot spoof a directory entry to bypass quotas.
      expect(
        () => preflightZipCentralDirectory(
          _buildSyntheticZip(<_ZipSpec>[
            const _ZipSpec(
              filename: 'spoofed_dir',
              payload: <int>[1, 2],
              uncompressedSize: 500,
              versionMadeBy: 0x0A14,
              externalFileAttributes: 0x41ED0000,
            ),
          ]),
          maxEntries: 10,
          maxUncompressedBytes: 100,
        ),
        throwsA(isA<ValidationError>()),
      );

      // Directory entries declaring non-zero uncompressed size are rejected.
      expect(
        () => preflightZipCentralDirectory(
          _buildSyntheticZip(<_ZipSpec>[
            const _ZipSpec(
              filename: 'dir/',
              payload: <int>[],
              uncompressedSize: 128,
              versionMadeBy: 0x0314,
              externalFileAttributes: 0x41ED0000,
            ),
          ]),
          maxEntries: 10,
          maxUncompressedBytes: 1024,
        ),
        throwsA(isA<ValidationError>()),
      );
      expect(
        () => preflightZipCentralDirectory(
          _buildSyntheticZip(<_ZipSpec>[
            const _ZipSpec(
              filename: 'unix_dir',
              payload: <int>[],
              uncompressedSize: 64,
              versionMadeBy: 0x0314,
              externalFileAttributes: 0x41ED0000,
            ),
          ]),
          maxEntries: 10,
          maxUncompressedBytes: 1024,
        ),
        throwsA(isA<ValidationError>()),
      );
    });

    test('BoundedMemoryOutputStream enforces quota and preserves buffer on subset/back-reference', () {
      final stream = BoundedMemoryOutputStream(remainingBytes: 10);
      stream.writeBytes(utf8.encode('abc'));
      stream.writeBackReference(3, 3);
      expect(utf8.decode(stream.subset(0, 6)), 'abcabc');
      expect(utf8.decode(stream.takeBytes()), 'abcabc');

      final tight = BoundedMemoryOutputStream(remainingBytes: 4);
      tight.writeBytes(const <int>[1, 2, 3]);
      expect(
        () => tight.writeBytes(const <int>[4, 5]),
        throwsA(isA<ValidationError>()),
      );

      // Multi-MiB DEFLATE-style back-references complete cleanly in O(N).
      const totalBytes = 4 * 1024 * 1024;
      final large = BoundedMemoryOutputStream(remainingBytes: totalBytes);
      large.writeBytes(const <int>[1, 2, 3, 4]);
      final watch = Stopwatch()..start();
      for (var written = 4; written < totalBytes;) {
        final chunk = totalBytes - written < 4096 ? totalBytes - written : 4096;
        large.writeBackReference(4, chunk);
        written += chunk;
      }
      watch.stop();
      expect(large.length, totalBytes);
      expect(large.bytesWritten, totalBytes);
      final output = large.takeBytes();
      expect(output.length, totalBytes);
      expect(output.sublist(totalBytes - 4), const <int>[1, 2, 3, 4]);
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));

      // Oversized InputStream length is rejected before materializing bytes.
      final guarded = BoundedMemoryOutputStream(remainingBytes: 16);
      final oversized = _OversizedLengthInputStream(reportedLength: 17);
      expect(
        () => guarded.writeStream(oversized),
        throwsA(isA<ValidationError>()),
      );
      expect(oversized.materialized, isFalse);

      // Negative and unknown-length increments fail closed.
      expect(
        () => advanceArchiveByteQuota(
          bytesWritten: 2,
          remainingBytes: 10,
          count: -1,
          onQuotaExceeded: ValidationError.new,
          label: 'ZIP',
        ),
        throwsA(isA<ValidationError>()),
      );
      final negativeStream = _OversizedLengthInputStream(reportedLength: -1);
      expect(
        () => guarded.writeStream(negativeStream),
        throwsA(isA<ValidationError>()),
      );
      expect(negativeStream.materialized, isFalse);
    });

    test('extractZipEntriesBounded extracts valid files and enforces cumulative quotas', () {
      final archive = Archive()
        ..addFile(ArchiveFile.string('dir/one.txt', 'hello'))
        ..addFile(ArchiveFile.string('dir/two.txt', 'world'));
      final zipBytes = Uint8List.fromList(ZipEncoder().encode(archive));

      final files = extractZipEntriesBounded(
        zipBytes,
        maxEntries: 10,
        maxUncompressedBytes: 100,
      );
      expect(
        files.keys,
        unorderedEquals(<String>['dir/one.txt', 'dir/two.txt']),
      );
      expect(utf8.decode(files['dir/one.txt']!), 'hello');
      expect(utf8.decode(files['dir/two.txt']!), 'world');

      expect(
        () => extractZipEntriesBounded(
          zipBytes,
          maxEntries: 10,
          maxUncompressedBytes: 5,
        ),
        throwsA(isA<ValidationError>()),
      );
      expect(
        () => extractZipEntriesBounded(
          zipBytes,
          maxEntries: 1,
          maxUncompressedBytes: 100,
        ),
        throwsA(isA<ValidationError>()),
      );
    });
  });

  group('ExtensionCookieJar & MultiHeaderStreamedResponse', () {
    test('clamps huge Max-Age and purges expired entries before evicting live entries', () {
      final baseTime = DateTime.utc(2026, 3, 1, 12, 0, 0);
      final jar = ExtensionCookieJar();

      jar.recordSetCookies('example.com', const <String>[
        'huge=val; Max-Age=9999999999999999999',
      ], now: baseTime);
      expect(jar.headerForHost('example.com', now: baseTime), 'huge=val');

      // Fill per-host cookies with 1 short-lived cookie and 62 live cookies,
      // then trigger capacity with a new cookie after the short-lived expires.
      jar.recordSetCookies('cap.example.com', <String>[
        'expired=old; Max-Age=5',
        for (var i = 0; i < ExtensionCookieJar.maxCookiesPerHost - 1; i++)
          'live$i=v$i; Max-Age=300',
      ], now: baseTime);
      final later = baseTime.add(const Duration(seconds: 10));
      jar.recordSetCookies('cap.example.com', const <String>[
        'fresh=new; Max-Age=300',
      ], now: later);
      final header = jar.headerForHost('cap.example.com', now: later)!;
      expect(header, contains('live0=v0'));
      expect(header, contains('fresh=new'));
      expect(header, isNot(contains('expired=')));

      // Fill host table with 1 expired host + (maxHosts - 1) live hosts.
      final hostJar = ExtensionCookieJar();
      hostJar.recordSetCookies('old.example.com', const <String>[
        'a=1; Max-Age=5',
      ], now: baseTime);
      for (var i = 0; i < ExtensionCookieJar.maxHosts - 1; i++) {
        hostJar.recordSetCookies('live$i.example.com', const <String>[
          'a=1; Max-Age=300',
        ], now: baseTime);
      }
      hostJar.recordSetCookies('new.example.com', const <String>[
        'a=1; Max-Age=300',
      ], now: later);
      expect(hostJar.headerForHost('live0.example.com', now: later), 'a=1');
      expect(hostJar.headerForHost('new.example.com', now: later), 'a=1');
      expect(hostJar.headerForHost('old.example.com', now: later), isNull);
    });

    test('preserves multiple Set-Cookie headers with comma Expires via MultiHeaderStreamedResponse', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        request.response.headers.add(
          HttpHeaders.setCookieHeader,
          'session=abc123; Expires=Wed, 21 Oct 2099 07:28:00 GMT; Path=/',
        );
        request.response.headers.add(
          HttpHeaders.setCookieHeader,
          'prefs=dark; Expires=Thu, 22 Oct 2099 07:28:00 GMT; Path=/',
        );
        request.response.write('ok');
        await request.response.close();
      });

      final rawClient = NoRedirectHttpClient();
      addTearDown(rawClient.close);
      final streamed = await rawClient.send(
        http.Request(
          'GET',
          Uri.parse('http://127.0.0.1:${server.port}/cookies'),
        ),
      );
      expect(streamed, isA<MultiHeaderStreamedResponse>());
      final rawCookies =
          (streamed as MultiHeaderStreamedResponse).rawHeaders['set-cookie'];
      expect(rawCookies, hasLength(2));
      expect(rawCookies![0], contains('Wed, 21 Oct 2099'));
      expect(rawCookies[1], contains('Thu, 22 Oct 2099'));
      await streamed.stream.drain<void>();

      final jar = ExtensionCookieJar();
      final executor = OutboundHttpExecutor(
        directClient: _CallbackClient(
          (_) async => MultiHeaderStreamedResponse(
            http.ByteStream.fromBytes(utf8.encode('ok')),
            200,
            rawHeaders: <String, List<String>>{'set-cookie': rawCookies},
            headers: <String, String>{'set-cookie': rawCookies.join(', ')},
          ),
        ),
      );
      addTearDown(executor.close);
      await executor.execute(
        url: 'https://example.com/cookies',
        allowedHosts: const <String>['example.com'],
        jpProxyPolicy: JpProxyPolicy.never,
        maxBytes: 1024,
        cookieJar: jar,
      );
      expect(
        jar.headerForHost('example.com', isHttps: true),
        'session=abc123; prefs=dark',
      );
    });

    test('OutboundHttpExecutor preserves comma-Expires multi-cookie Set-Cookie header on plain StreamedResponse', () async {
      final jar = ExtensionCookieJar();
      const joinedSetCookie =
          'session=abc123; Expires=Wed, 21 Oct 2099 07:28:00 GMT; Path=/, '
          'prefs=dark; Expires=Thu, 22 Oct 2099 07:28:00 GMT; Path=/';
      final executor = OutboundHttpExecutor(
        directClient: _CallbackClient(
          (_) async => http.StreamedResponse(
            http.ByteStream.fromBytes(utf8.encode('ok')),
            200,
            headers: const <String, String>{'set-cookie': joinedSetCookie},
          ),
        ),
      );
      addTearDown(executor.close);
      await executor.execute(
        url: 'https://example.com/cookies',
        allowedHosts: const <String>['example.com'],
        jpProxyPolicy: JpProxyPolicy.never,
        maxBytes: 1024,
        cookieJar: jar,
      );
      expect(
        jar.headerForHost('example.com', isHttps: true),
        'session=abc123; prefs=dark',
      );
    });
  });

  group('ArrRunnerRpcServer & AsyncSerialQueue', () {
    test(
      'disables autoCompress and enforces X-Runner-Token on RPC routes',
      () async {
        final rpcServer = ArrRunnerRpcServer(
          runnerToken: 'runner-secret-token',
          mediaFetcher: RunnerMediaFetcher(
            httpExecutor: OutboundHttpExecutor(
              directClient: MockClient((_) async => http.Response('ok', 200)),
            ),
          ),
          onStageArtifact: (request) async => const StageArtifactResponse(
            stagedId: 'ext_1',
            sha256: 'abc',
            sizeBytes: 3,
          ),
          onDeleteArtifact: (_) async {},
          registerRoutes: (router) {
            router.post('/rpc/v1/echo', (shelf.Request request) async {
              final body = await ArrRunnerRpcServer.readJsonBody(request);
              return ArrRunnerRpcServer.jsonResponse(<String, Object?>{
                'value': ArrRunnerRpcServer.requireString(body, 'value'),
                'padding': 'x' * 4096,
              });
            });
          },
        );
        final server = await rpcServer.start(bindHost: '127.0.0.1', port: 0);
        addTearDown(() => rpcServer.close(force: true));

        final client = HttpClient();
        addTearDown(() => client.close(force: true));
        final request = await client.post(
          '127.0.0.1',
          server.port,
          '/rpc/v1/echo',
        );
        request.headers.set('accept-encoding', 'gzip');
        request.headers.set('content-type', 'application/json');
        request.headers.set('x-runner-token', 'runner-secret-token');
        request.write(jsonEncode(<String, Object?>{'value': 'hello'}));
        final response = await request.close();
        expect(response.statusCode, 200);
        expect(
          response.headers.value(HttpHeaders.contentEncodingHeader),
          isNull,
        );
        final body = await response.transform(utf8.decoder).join();
        expect(jsonDecode(body)['value'], 'hello');
        expect(response.headers.value('cache-control'), 'no-store');
        expect(response.headers.value('x-content-type-options'), 'nosniff');

        final unauthRequest = await client.post(
          '127.0.0.1',
          server.port,
          '/rpc/v1/echo',
        );
        unauthRequest.headers.set('content-type', 'application/json');
        unauthRequest.write('{}');
        final unauthResponse = await unauthRequest.close();
        expect(unauthResponse.statusCode, 401);
        await unauthResponse.drain<void>();
      },
    );

    test(
      'AsyncSerialQueue runs tasks strictly in FIFO order even after errors',
      () async {
        final queue = AsyncSerialQueue();
        final order = <String>[];
        final gate = Completer<void>();

        final first = queue.run<void>(() async {
          order.add('first-start');
          await gate.future;
          order.add('first-end');
        });
        final second = queue.run<void>(() async {
          order.add('second-throw');
          throw StateError('boom');
        });
        final third = queue.run<String>(() async {
          order.add('third');
          return 'ok';
        });

        gate.complete();
        await first;
        await expectLater(second, throwsA(isA<StateError>()));
        expect(await third, 'ok');
        expect(order, <String>[
          'first-start',
          'first-end',
          'second-throw',
          'third',
        ]);
      },
    );
  });

  group(
    'OutboundHttpExecutor.executeStream & RunnerMediaFetcher.fetchStream',
    () {
      test('discards 403 direct stream before retrying via JP proxy and streams final chunks lazily', () async {
        final directCancelled = Completer<void>();
        final directController = StreamController<List<int>>(
          onCancel: () {
            if (!directCancelled.isCompleted) {
              directCancelled.complete();
            }
          },
        );
        directController.add(utf8.encode('blocked'));
        addTearDown(() => directController.close().catchError((Object _) {}));

        final directClient = _CallbackClient((_) async {
          return http.StreamedResponse(
            http.ByteStream(directController.stream),
            403,
            headers: const <String, String>{'content-type': 'text/plain'},
          );
        });
        final proxyClient = _CallbackClient((_) async {
          return http.StreamedResponse(
            Stream<List<int>>.fromIterable(<List<int>>[
              <int>[1, 2, 3],
              <int>[4, 5, 6],
            ]),
            200,
            contentLength: 6,
            headers: const <String, String>{'content-type': 'audio/mpeg'},
          );
        });
        final executor = OutboundHttpExecutor(
          jpProxyUri: Uri.parse('http://proxy.example.com:8080'),
          directClient: directClient,
          proxyClient: proxyClient,
          dnsLookup: (host) async => <InternetAddress>[
            InternetAddress('93.184.216.34'),
          ],
        );
        addTearDown(executor.close);

        final result = await executor.executeStream(
          url: 'https://cdn.example.com/track.mp3',
          allowedHosts: const <String>['cdn.example.com'],
          jpProxyPolicy: JpProxyPolicy.fallback403451,
          maxBytes: 16,
        );
        await directCancelled.future.timeout(const Duration(seconds: 5));
        expect(result.statusCode, 200);
        expect(result.contentLength, 6);
        final collected = BytesBuilder(copy: false);
        await for (final chunk in result.bodyStream) {
          collected.add(chunk);
        }
        expect(collected.takeBytes(), <int>[1, 2, 3, 4, 5, 6]);
      });

      test('rejects non-raster and empty payloads with 415 without draining tail chunks', () async {
        var tailEmitted = false;
        final badController = StreamController<List<int>>();
        final badCancelled = Completer<void>();
        badController.onCancel = () {
          if (!badCancelled.isCompleted) {
            badCancelled.complete();
          }
        };
        badController.add(utf8.encode('<html>not an image</html>'));
        badController.onListen = () {
          scheduleMicrotask(() {
            if (!badController.isClosed && !badCancelled.isCompleted) {
              tailEmitted = true;
              badController.add(List<int>.filled(1024, 0x41));
            }
          });
        };
        addTearDown(() => badController.close().catchError((Object _) {}));

        final badFetcher = RunnerMediaFetcher(
          httpExecutor: OutboundHttpExecutor(
            directClient: _CallbackClient(
              (_) async => http.StreamedResponse(
                badController.stream,
                200,
                headers: const <String, String>{'content-type': 'image/png'},
              ),
            ),
          ),
        );
        addTearDown(badFetcher.httpExecutor.close);

        await expectLater(
          badFetcher.fetchStream(
            const RunnerFetchMediaRequest(
              url: 'https://cdn.example.com/fake.png',
              allowedHosts: <String>['cdn.example.com'],
              maxBytes: 4096,
              requireRasterImage: true,
            ),
          ),
          throwsA(isA<UnsupportedMediaTypeError>()),
        );
        await badCancelled.future.timeout(const Duration(seconds: 5));
        expect(tailEmitted, isFalse);

        // Empty 0-byte body with requireRasterImage fails closed with 415.
        final emptyFetcher = RunnerMediaFetcher(
          httpExecutor: OutboundHttpExecutor(
            directClient: _CallbackClient(
              (_) async => http.StreamedResponse(
                const Stream<List<int>>.empty(),
                200,
                contentLength: 0,
                headers: const <String, String>{'content-type': 'image/png'},
              ),
            ),
          ),
        );
        addTearDown(emptyFetcher.httpExecutor.close);
        await expectLater(
          emptyFetcher.fetchStream(
            const RunnerFetchMediaRequest(
              url: 'https://cdn.example.com/empty.png',
              allowedHosts: <String>['cdn.example.com'],
              maxBytes: 1024,
              requireRasterImage: true,
            ),
          ),
          throwsA(isA<UnsupportedMediaTypeError>()),
        );
      });

      test('ArrRunnerRpcServer serves POST /rpc/v1/media/stream and keeps /rpc/v1/media/fetch intact', () async {
        final pngChunk1 = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A];
        final pngChunk2 = <int>[0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D];
        final pngChunk3 = <int>[0x49, 0x48, 0x44, 0x52, 0x01, 0x02, 0x03, 0x04];
        final fullPng = <int>[...pngChunk1, ...pngChunk2, ...pngChunk3];

        final rpcServer = ArrRunnerRpcServer(
          runnerToken: 'stream-token',
          mediaFetcher: RunnerMediaFetcher(
            httpExecutor: OutboundHttpExecutor(
              directClient: _CallbackClient((_) async {
                return http.StreamedResponse(
                  Stream<List<int>>.fromIterable(<List<int>>[
                    pngChunk1,
                    pngChunk2,
                    pngChunk3,
                  ]),
                  200,
                  contentLength: fullPng.length,
                  headers: const <String, String>{
                    'content-type': 'application/octet-stream',
                  },
                );
              }),
            ),
          ),
          onStageArtifact: (_) async => const StageArtifactResponse(
            stagedId: 'ext_1',
            sha256: 'abc',
            sizeBytes: 3,
          ),
          onDeleteArtifact: (_) async {},
        );
        final server = await rpcServer.start(bindHost: '127.0.0.1', port: 0);
        addTearDown(() => rpcServer.close(force: true));

        final payload = jsonEncode(
          const RunnerFetchMediaRequest(
            url: 'https://cdn.example.com/page.png',
            allowedHosts: <String>['cdn.example.com'],
            maxBytes: 1024,
            requireRasterImage: true,
          ).toJson(),
        );

        final client = HttpClient();
        addTearDown(() => client.close(force: true));

        final streamRequest = await client.post(
          '127.0.0.1',
          server.port,
          '/rpc/v1/media/stream',
        );
        streamRequest.headers.set('content-type', 'application/json');
        streamRequest.headers.set('x-runner-token', 'stream-token');
        streamRequest.write(payload);
        final streamResponse = await streamRequest.close();
        expect(streamResponse.statusCode, 200);
        expect(
          streamResponse.headers.contentType?.mimeType,
          'application/octet-stream',
        );
        expect(
          streamResponse.headers.value('x-media-content-type'),
          'image/png',
        );
        expect(streamResponse.headers.value('cache-control'), 'no-store');
        expect(
          streamResponse.headers.value('x-content-type-options'),
          'nosniff',
        );
        expect(
          streamResponse.headers.value(mediaStreamFramingHeader),
          mediaStreamFramingVersion,
        );
        expect(
          streamResponse.headers.value(mediaStreamContentLengthHeader),
          '${fullPng.length}',
        );
        expect(streamResponse.contentLength, -1);
        final framedBytes = await streamResponse.fold<BytesBuilder>(
          BytesBuilder(copy: false),
          (builder, chunk) => builder..add(chunk),
        );
        final reader = MediaStreamFrameReader(
          Stream<List<int>>.value(framedBytes.takeBytes()),
          deadline: DateTime.now().add(const Duration(seconds: 5)),
          timeoutMessage: 'timed out',
        );
        final decodedPayload = BytesBuilder(copy: false);
        var sawEnd = false;
        while (!sawEnd) {
          final tag = await reader.readTag();
          expect(tag, isNotNull);
          if (tag == mediaStreamDataFrame) {
            final len = await reader.readUint32BigEndian(eofMessage: 'eof');
            decodedPayload.add(
              await reader.readExactBytes(len, eofMessage: 'eof'),
            );
          } else if (tag == mediaStreamEndFrame) {
            final total = await reader.readUint64BigEndian(eofMessage: 'eof');
            expect(total, fullPng.length);
            sawEnd = true;
          } else {
            fail('Unexpected frame tag: $tag');
          }
        }
        expect(await reader.readTag(), isNull);
        expect(decodedPayload.takeBytes(), fullPng);

        // Legacy JSON base64 endpoint continues working identically.
        final fetchRequest = await client.post(
          '127.0.0.1',
          server.port,
          '/rpc/v1/media/fetch',
        );
        fetchRequest.headers.set('content-type', 'application/json');
        fetchRequest.headers.set('x-runner-token', 'stream-token');
        fetchRequest.write(payload);
        final fetchResponse = await fetchRequest.close();
        expect(fetchResponse.statusCode, 200);
        final fetchJson = jsonDecode(
          await fetchResponse.transform(utf8.decoder).join(),
        ) as Map<String, Object?>;
        final decodedFetch = RunnerFetchMediaResponse.fromJson(fetchJson);
        expect(decodedFetch.contentType, 'image/png');
        expect(decodedFetch.sizeBytes, fullPng.length);
        expect(base64Decode(decodedFetch.base64Bytes), fullPng);
      });

      test('ArrRunnerRpcServer returns 502 response_size_exceeded for declared and chunked overflows', () async {
        var mode = 'declared';
        final rpcServer = ArrRunnerRpcServer(
          runnerToken: 'stream-token',
          mediaFetcher: RunnerMediaFetcher(
            httpExecutor: OutboundHttpExecutor(
              directClient: _CallbackClient((_) async {
                if (mode == 'declared') {
                  return http.StreamedResponse(
                    Stream<List<int>>.value(List<int>.filled(32, 0x41)),
                    200,
                    contentLength: 32,
                    headers: const <String, String>{
                      'content-type': 'application/octet-stream',
                    },
                  );
                }
                return http.StreamedResponse(
                  Stream<List<int>>.fromIterable(<List<int>>[
                    <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A],
                    List<int>.filled(24, 0x42),
                  ]),
                  200,
                  headers: const <String, String>{
                    'content-type': 'application/octet-stream',
                  },
                );
              }),
            ),
          ),
          onStageArtifact: (_) async => const StageArtifactResponse(
            stagedId: 'ext_1',
            sha256: 'abc',
            sizeBytes: 3,
          ),
          onDeleteArtifact: (_) async {},
        );
        final server = await rpcServer.start(bindHost: '127.0.0.1', port: 0);
        addTearDown(() => rpcServer.close(force: true));

        final client = HttpClient();
        addTearDown(() => client.close(force: true));

        Future<({int statusCode, Map<String, Object?> json})> postStream({
          required int maxBytes,
          required bool requireRasterImage,
        }) async {
          final req = await client.post(
            '127.0.0.1',
            server.port,
            '/rpc/v1/media/stream',
          );
          req.headers.set('content-type', 'application/json');
          req.headers.set('x-runner-token', 'stream-token');
          req.write(
            jsonEncode(
              RunnerFetchMediaRequest(
                url: 'https://cdn.example.com/oversized.bin',
                allowedHosts: const <String>['cdn.example.com'],
                maxBytes: maxBytes,
                requireRasterImage: requireRasterImage,
              ).toJson(),
            ),
          );
          final res = await req.close();
          final body = await res.transform(utf8.decoder).join();
          return (
            statusCode: res.statusCode,
            json: jsonDecode(body) as Map<String, Object?>,
          );
        }

        // Declared Content-Length exceeds request.maxBytes.
        final declared = await postStream(
          maxBytes: 16,
          requireRasterImage: false,
        );
        expect(declared.statusCode, 502);
        expect(
          (declared.json['error'] as Map<String, Object?>)['code'],
          'response_size_exceeded',
        );

        // Chunked response (no Content-Length) exceeds request.maxBytes during peek.
        mode = 'chunked';
        final chunked = await postStream(
          maxBytes: 16,
          requireRasterImage: true,
        );
        expect(chunked.statusCode, 502);
        expect(
          (chunked.json['error'] as Map<String, Object?>)['code'],
          'response_size_exceeded',
        );

        // Direct executeStream chunked overflow (no peek) throws response_size_exceeded.
        final streamed = await rpcServer.mediaFetcher.httpExecutor
            .executeStream(
              url: 'https://cdn.example.com/oversized.bin',
              allowedHosts: const <String>['cdn.example.com'],
              jpProxyPolicy: JpProxyPolicy.never,
              maxBytes: 16,
            );
        await expectLater(
          streamed.bodyStream.drain<void>(),
          throwsA(
            isA<UpstreamError>().having(
              (error) => error.code,
              'code',
              'response_size_exceeded',
            ),
          ),
        );
      });
    },
  );

  group('ArrRunnerRpcTransport Retry-After propagation', () {
    test('parses delta-seconds, HTTP-date, past date, and clamps huge values on 429', () async {
      var headersToSend = const <String, String>{};
      final transport = ArrRunnerRpcTransport(
        baseUrl: 'http://runner.internal:8080',
        token: 'runner-secret',
        serviceName: 'test-runner',
        maxResponseBytes: 1024 * 1024,
        httpClient: _CallbackClient(
          (_) async => http.StreamedResponse(
            Stream<List<int>>.value(
              utf8.encode(
                '{"error":{"code":"rate_limited","message":"slow down"}}',
              ),
            ),
            429,
            headers: headersToSend,
          ),
        ),
      );
      addTearDown(transport.close);

      headersToSend = const <String, String>{'Retry-After': '7200'};
      await expectLater(
        transport.postJson(const <String>['rpc', 'v1', 'ping'], const {}),
        throwsA(
          isA<RateLimitError>().having(
            (error) => error.retryAfter,
            'retryAfter',
            const Duration(hours: 2),
          ),
        ),
      );

      final futureDate = DateTime.now().toUtc().add(
        const Duration(seconds: 3600),
      );
      headersToSend = <String, String>{
        'retry-after': HttpDate.format(futureDate),
      };
      await expectLater(
        transport.deleteArtifact('ext_1'),
        throwsA(
          isA<RateLimitError>().having(
            (error) => error.retryAfter?.inSeconds,
            'retryAfter.inSeconds',
            inInclusiveRange(3540, 3605),
          ),
        ),
      );

      final pastDate = DateTime.now().toUtc().subtract(
        const Duration(minutes: 5),
      );
      headersToSend = <String, String>{
        'retry-after': HttpDate.format(pastDate),
      };
      expect(
        (transport.mapError(
          429,
          '{}',
          headers: headersToSend,
        ) as RateLimitError).retryAfter,
        Duration.zero,
      );

      final hugeFile = File(
        '${Directory.current.path}/.dart_tool/test_tmp/retry_after_unused.bin',
      );
      headersToSend = const <String, String>{
        'retry-after': '999999999999999999999',
      };
      await expectLater(
        transport.streamMediaToFile(
          const RunnerFetchMediaRequest(
            url: 'https://cdn.example.com/item.bin',
            allowedHosts: <String>['cdn.example.com'],
            maxBytes: 1024,
          ),
          hugeFile,
        ),
        throwsA(
          isA<RateLimitError>().having(
            (error) => error.retryAfter,
            'retryAfter',
            const Duration(hours: 24),
          ),
        ),
      );
    });
  });

  group('ArrServerIntegrations.create rollback', () {
    test('closes earlier owned clients when a later client URL is invalid', () {
      final trackedClients = <_TrackingHttpClient>[];
      final config = _TestArrServerConfig(
        keigosubUrl: 'https://keigosub.example.com',
        keigosubApiKey: 'ks-key',
        webhookUrl: 'https://webhook.example.com/hook',
        webhookSecret: 'wh-secret',
        prowlarrUrl: 'ftp://invalid-prowlarr.example.com',
        prowlarrApiKey: 'pr-key',
      );
      final tempDir = createPackageTestTempDir('arr_rollback_');
      final dbManager = SqliteDatabaseManager.open(':memory:');
      addTearDown(dbManager.close);
      HttpOverrides.runZoned(
        () {
          expect(
            () => ArrServerIntegrations.create(
              config: config,
              authRepository: AuthRepository(dbManager),
              dataDirectory: tempDir,
              sessionCookieName: 'test_session',
              webhookLoggerName: 'test.webhook',
              redactor: SecretRedactor(),
            ),
            throwsArgumentError,
          );
        },
        createHttpClient: (_) {
          final client = _TrackingHttpClient();
          trackedClients.add(client);
          return client;
        },
      );
      expect(trackedClients, hasLength(2));
      for (final client in trackedClients) {
        expect(client.closed, isTrue);
      }
    });
  });
}

final class _ZipSpec {
  const _ZipSpec({
    required this.filename,
    required this.payload,
    required this.uncompressedSize,
    this.generalPurposeBitFlag = 0,
    this.versionMadeBy = 0x0314,
    this.externalFileAttributes = 0x81A40000,
  });

  final String filename;
  final List<int> payload;
  final int uncompressedSize;
  final int generalPurposeBitFlag;
  final int versionMadeBy;
  final int externalFileAttributes;
}

Uint8List _buildSyntheticZip(List<_ZipSpec> entries) {
  final buffer = BytesBuilder(copy: false);
  final centralDirectory = BytesBuilder(copy: false);

  for (final entry in entries) {
    final nameBytes = utf8.encode(entry.filename);
    final localOffset = buffer.length;

    final localHeader = ByteData(30)
      ..setUint32(0, 0x04034B50, Endian.little)
      ..setUint16(4, 20, Endian.little)
      ..setUint16(6, entry.generalPurposeBitFlag, Endian.little)
      ..setUint16(8, 0, Endian.little)
      ..setUint16(10, 0, Endian.little)
      ..setUint16(12, 0, Endian.little)
      ..setUint32(14, 0, Endian.little)
      ..setUint32(18, entry.payload.length, Endian.little)
      ..setUint32(22, entry.uncompressedSize, Endian.little)
      ..setUint16(26, nameBytes.length, Endian.little)
      ..setUint16(28, 0, Endian.little);
    buffer.add(localHeader.buffer.asUint8List());
    buffer.add(nameBytes);
    buffer.add(entry.payload);

    final cdHeader = ByteData(46)
      ..setUint32(0, 0x02014B50, Endian.little)
      ..setUint16(4, entry.versionMadeBy, Endian.little)
      ..setUint16(6, 20, Endian.little)
      ..setUint16(8, entry.generalPurposeBitFlag, Endian.little)
      ..setUint16(10, 0, Endian.little)
      ..setUint16(12, 0, Endian.little)
      ..setUint16(14, 0, Endian.little)
      ..setUint32(16, 0, Endian.little)
      ..setUint32(20, entry.payload.length, Endian.little)
      ..setUint32(24, entry.uncompressedSize, Endian.little)
      ..setUint16(28, nameBytes.length, Endian.little)
      ..setUint16(30, 0, Endian.little)
      ..setUint16(32, 0, Endian.little)
      ..setUint16(34, 0, Endian.little)
      ..setUint16(36, 0, Endian.little)
      ..setUint32(38, entry.externalFileAttributes, Endian.little)
      ..setUint32(42, localOffset, Endian.little);
    centralDirectory.add(cdHeader.buffer.asUint8List());
    centralDirectory.add(nameBytes);
  }

  final cdOffset = buffer.length;
  final cdBytes = centralDirectory.takeBytes();
  buffer.add(cdBytes);

  final eocd = ByteData(22)
    ..setUint32(0, 0x06054B50, Endian.little)
    ..setUint16(4, 0, Endian.little)
    ..setUint16(6, 0, Endian.little)
    ..setUint16(8, entries.length, Endian.little)
    ..setUint16(10, entries.length, Endian.little)
    ..setUint32(12, cdBytes.length, Endian.little)
    ..setUint32(16, cdOffset, Endian.little)
    ..setUint16(20, 0, Endian.little);
  buffer.add(eocd.buffer.asUint8List());
  return buffer.takeBytes();
}

final class _CallbackClient extends http.BaseClient {
  _CallbackClient(this._handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest request)
  _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _handler(request);
}

final class _OversizedLengthInputStream extends InputStream {
  _OversizedLengthInputStream({required this.reportedLength})
    : super(byteOrder: ByteOrder.littleEndian);

  final int reportedLength;
  bool materialized = false;

  @override
  int get length => reportedLength;

  @override
  bool get isEOS {
    materialized = true;
    throw StateError('Must not probe EOS when length exceeds quota.');
  }

  @override
  int get position => 0;

  @override
  set position(int v) {}

  @override
  bool open() => true;

  @override
  Future<void> close() async {}

  @override
  void closeSync() {}

  @override
  int readByte() {
    materialized = true;
    throw StateError('Must not read bytes when length exceeds quota.');
  }

  @override
  int readInto(Uint8List into, int at, int count) {
    materialized = true;
    throw StateError('Must not read bytes when length exceeds quota.');
  }

  @override
  void reset() {}

  @override
  void rewind([int length = 1]) {}

  @override
  void setPosition(int v) {}

  @override
  void skip(int length) {}

  @override
  InputStream subset({int? position, int? length, int? bufferSize}) {
    materialized = true;
    throw StateError('Must not materialize bytes when length exceeds quota.');
  }

  @override
  Uint8List toUint8List() {
    materialized = true;
    throw StateError('Must not materialize bytes when length exceeds quota.');
  }
}

final class _TestArrServerConfig implements ArrServerConfig {
  _TestArrServerConfig({
    this.keigosubUrl,
    this.keigosubApiKey,
    this.prowlarrUrl,
    this.prowlarrApiKey,
    this.webhookUrl,
    this.webhookSecret,
  });

  @override
  final AuthMode authMode = AuthMode.local;

  @override
  final String? apiKey = null;

  @override
  final String? publicBaseUrl = null;

  @override
  final TrustedProxyPolicy trustedProxyPolicy = TrustedProxyPolicy.parse(null);

  @override
  final bool hasValidTrustedProxyPolicy = true;

  @override
  final String? keigosubUrl;

  @override
  final String? keigosubApiKey;

  @override
  final String? prowlarrUrl;

  @override
  final String? prowlarrApiKey;

  @override
  final String? sabnzbdUrl = null;

  @override
  final String? sabnzbdApiKey = null;

  @override
  final String? qbittorrentUrl = null;

  @override
  final String? qbittorrentUsername = null;

  @override
  final String? qbittorrentPassword = null;

  @override
  final List<RemotePathMapping> remotePathMappings =
      const <RemotePathMapping>[];

  @override
  final String? webhookUrl;

  @override
  final String? webhookSecret;

  @override
  final String webhookInstanceId = 'test-instance';

  @override
  final String? staticDir = null;
}

final class _TrackingHttpClient implements HttpClient {
  bool closed = false;

  @override
  bool autoUncompress = true;

  @override
  Duration? connectionTimeout;

  @override
  Duration idleTimeout = const Duration(seconds: 15);

  @override
  String? userAgent;

  @override
  set findProxy(String Function(Uri url)? f) {}

  @override
  void close({bool force = false}) {
    closed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
