import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:js_source_runtime/js_source_runtime.dart';
import 'package:phonarr_runner/phonarr_runner.dart';
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_zip_builder.dart';

const String _sampleExtensionScript = r'''
async function browse(options) {
  const sort = (options && options.sort) || '';
  const page = (options && options.page) || 1;
  const settings = phonarrHost.getSettings();
  const res = await phonarrHost.fetch({
    url: 'https://audio.example.com/api/browse?sort=' + encodeURIComponent(sort) + '&page=' + page + '&lang=' + (settings.lang || 'ja'),
    headers: { 'Accept': 'application/json' },
  });
  const data = JSON.parse(res.body);
  return {
    items: data.items,
    hasMore: data.hasMore,
  };
}

function search(query, options) {
  const page = (options && options.page) || 1;
  const filters = (options && options.filters) || {};
  return {
    items: [
      {
        providerId: 'example.audio',
        externalId: 'work-' + page,
        title: 'Result for ' + query,
        creators: ['Voice Actor'],
        tags: [filters.tag || 'asmr'],
        language: 'ja',
        contentRating: 'safe',
        coverRef: 'https://img.cdn.example.com/cover.png',
      }
    ],
    hasMore: false,
  };
}

async function getWorkDetail(externalId) {
  const res = await phonarrHost.fetch({
    url: 'https://audio.example.com/api/work/' + encodeURIComponent(externalId),
  });
  const data = JSON.parse(res.body);
  return {
    providerId: 'example.audio',
    externalId: externalId,
    canonicalUrl: 'https://audio.example.com/works/' + externalId,
    title: data.title,
    creators: ['Circle A'],
    tags: ['binaural'],
    language: 'ja',
    contentRating: 'safe',
    description: 'Cookie seen: ' + (data.cookieSeen || ''),
    unitCount: 3,
  };
}

function getDownloadPlan(externalId) {
  if (externalId === 'tree-work') {
    return {
      kind: 'file_tree',
      files: [
        {
          relativePath: 'tracks/01.flac',
          url: 'https://media.cdn.example.com/tree/01.flac',
          headers: { 'Referer': 'https://audio.example.com/' },
          sizeBytes: 1024,
        },
        {
          relativePath: 'tracks/02.flac',
          url: 'https://media.cdn.example.com/tree/02.flac',
          sizeBytes: 2048,
        },
      ],
    };
  }
  return {
    kind: 'archive',
    volumes: [
      {
        url: 'https://media.cdn.example.com/archive/' + externalId + '.zip',
        filename: externalId + '.zip',
        headers: { 'Referer': 'https://audio.example.com/' },
        sizeBytes: 4096,
      },
    ],
  };
}
''';

PxPackage _loadSamplePackage({String jpProxyPolicy = 'never'}) {
  final bytes = buildPxZip(
    manifest: sampleManifest(jpProxyPolicy: jpProxyPolicy),
    script: _sampleExtensionScript,
  );
  return const PxPackageLoader().loadBytes(bytes);
}

void main() {
  test('executes browse, search, getWorkDetail, and both download plans in QuickJS-ng', () async {
    String? lastCookieHeader;
    final directClient = MockClient((http.Request request) async {
      if (request.url.path == '/api/browse') {
        expect(request.url.queryParameters['sort'], equals('popular'));
        expect(request.url.queryParameters['lang'], equals('en'));
        return http.Response(
          jsonEncode(<String, Object?>{
            'items': <Object?>[
              <String, Object?>{
                'providerId': 'example.audio',
                'externalId': 'W001',
                'title': 'Sample Voicework',
                'contentRating': 'safe',
              },
            ],
            'hasMore': true,
          }),
          200,
          headers: <String, String>{
            'content-type': 'application/json',
            'set-cookie': 'session=abc123; Path=/; HttpOnly',
          },
        );
      }
      if (request.url.path == '/api/work/W001') {
        lastCookieHeader = request.headers['cookie'];
        return http.Response(
          jsonEncode(<String, Object?>{
            'title': 'Sample Voicework',
            'cookieSeen': lastCookieHeader ?? '',
          }),
          200,
          headers: <String, String>{'content-type': 'application/json'},
        );
      }
      return http.Response('not found', 404);
    });

    final executor = OutboundHttpExecutor(directClient: directClient);
    addTearDown(executor.close);
    final runtime = PxExtensionRuntime(httpExecutor: executor);
    final package = _loadSamplePackage();

    final browsePage = await runtime.browse(
      extensionKey: 'ext-a',
      package: package,
      sort: 'popular',
      page: 1,
      settings: const <String, Object?>{'lang': 'en'},
    );
    expect(browsePage.items, hasLength(1));
    expect(browsePage.items.first.externalId, equals('W001'));
    expect(browsePage.hasMore, isTrue);

    final searchPage = await runtime.search(
      extensionKey: 'ext-a',
      package: package,
      query: 'rain',
      page: 2,
      filters: const <String, Object?>{'tag': 'healing'},
    );
    expect(searchPage.items.single.title, equals('Result for rain'));
    expect(searchPage.items.single.tags, equals(<String>['healing']));

    // Same extension retains host-scoped in-memory cookie.
    final detailSame = await runtime.getWorkDetail(
      extensionKey: 'ext-a',
      package: package,
      externalId: 'W001',
    );
    expect(detailSame.description, equals('Cookie seen: session=abc123'));

    // Distinct extension does NOT inherit cookies from ext-a.
    final detailOther = await runtime.getWorkDetail(
      extensionKey: 'ext-b',
      package: package,
      externalId: 'W001',
    );
    expect(detailOther.description, equals('Cookie seen: '));

    final archivePlan = await runtime.getDownloadPlan(
      extensionKey: 'ext-a',
      package: package,
      externalId: 'W001',
    );
    expect(archivePlan, isA<ArchiveDownloadPlan>());
    final archive = archivePlan as ArchiveDownloadPlan;
    expect(archive.volumes.single.filename, equals('W001.zip'));

    final treePlan = await runtime.getDownloadPlan(
      extensionKey: 'ext-a',
      package: package,
      externalId: 'tree-work',
    );
    expect(treePlan, isA<FileTreeDownloadPlan>());
    final tree = treePlan as FileTreeDownloadPlan;
    expect(tree.files, hasLength(2));
    expect(tree.files.first.relativePath, equals('tracks/01.flac'));
  });

  test(
    'freezes phonarrHost and settings and isolates globals across calls',
    () async {
      final script = r'''
function browse() {
  'use strict';
  const settings = phonarrHost.getSettings();
  let mutated = false;
  try {
    settings.nested.flag = false;
  } catch (_) {
    mutated = true;
  }
  const previousLeak = globalThis.__leak || 'none';
  globalThis.__leak = 'leaked';
  let hostFrozen = Object.isFrozen(phonarrHost);
  return {
    items: [
      {
        providerId: 'example.audio',
        externalId: 'state',
        title: previousLeak + ':' + mutated + ':' + hostFrozen + ':' + settings.nested.flag,
        contentRating: 'safe',
      }
    ],
    hasMore: false,
  };
}
''';
      final package = const PxPackageLoader().loadBytes(
        buildPxZip(manifest: sampleManifest(), script: script),
      );
      final executor = OutboundHttpExecutor(
        directClient: MockClient((_) async => http.Response('', 200)),
      );
      addTearDown(executor.close);
      final runtime = PxExtensionRuntime(httpExecutor: executor);

      final first = await runtime.browse(
        extensionKey: 'ext-iso',
        package: package,
        settings: const <String, Object?>{
          'nested': <String, Object?>{'flag': true},
        },
      );
      final second = await runtime.browse(
        extensionKey: 'ext-iso',
        package: package,
        settings: const <String, Object?>{
          'nested': <String, Object?>{'flag': true},
        },
      );

      expect(first.items.single.title, equals('none:true:true:true'));
      expect(second.items.single.title, equals('none:true:true:true'));
    },
  );

  test(
    'enforces allowedHosts and SSRF loopback blocking inside JS fetch',
    () async {
      final script = r'''
async function search(query) {
  await phonarrHost.fetch({ url: query });
  return { items: [], hasMore: false };
}
''';
      final package = const PxPackageLoader().loadBytes(
        buildPxZip(manifest: sampleManifest(), script: script),
      );
      // Use real PublicHttpClient so loopback SSRF protection is exercised end-to-end.
      final executor = OutboundHttpExecutor();
      addTearDown(executor.close);
      final runtime = PxExtensionRuntime(httpExecutor: executor);

      await expectLater(
        runtime.search(
          extensionKey: 'ext-sec',
          package: package,
          query: 'https://evil.example.org/secret',
        ),
        throwsA(isA<UpstreamError>()),
      );

      await expectLater(
        runtime.search(
          extensionKey: 'ext-sec',
          package: package,
          query: 'http://127.0.0.1:8091/healthz',
        ),
        throwsA(isA<UpstreamError>()),
      );

      await expectLater(
        runtime.search(
          extensionKey: 'ext-sec',
          package: package,
          query: 'http://[::1]:8091/healthz',
        ),
        throwsA(isA<UpstreamError>()),
      );
    },
  );

  test('rejects unsafe download plan URLs and traversal paths', () async {
    final script = r'''
function getDownloadPlan(externalId) {
  if (externalId === 'off-host') {
    return { kind: 'archive', volumes: [{ url: 'https://evil.example.org/a.zip', filename: 'a.zip' }] };
  }
  if (externalId === 'loopback') {
    return { kind: 'archive', volumes: [{ url: 'http://127.0.0.1/a.zip', filename: 'a.zip' }] };
  }
  if (externalId === 'traversal-file') {
    return { kind: 'file_tree', files: [{ relativePath: '../evil.flac', url: 'https://media.cdn.example.com/a.flac' }] };
  }
  return { kind: 'archive', volumes: [{ url: 'https://media.cdn.example.com/a.zip', filename: '../a.zip' }] };
}
''';
    final package = const PxPackageLoader().loadBytes(
      buildPxZip(manifest: sampleManifest(), script: script),
    );
    final executor = OutboundHttpExecutor(
      directClient: MockClient((_) async => http.Response('', 200)),
    );
    addTearDown(executor.close);
    final runtime = PxExtensionRuntime(httpExecutor: executor);

    for (final id in const <String>[
      'off-host',
      'loopback',
      'traversal-file',
      'traversal-archive',
    ]) {
      await expectLater(
        runtime.getDownloadPlan(
          extensionKey: 'ext-plan',
          package: package,
          externalId: id,
        ),
        throwsA(isA<ForbiddenError>()),
        reason: 'Expected download plan "$id" to be rejected',
      );
    }
  });

  test(
    'strips sensitive headers on cross-origin redirect and caps hops',
    () async {
      final observedHeaders = <String, Map<String, String>>{};
      final directClient = MockClient((http.Request request) async {
        observedHeaders[request.url.toString()] = Map<String, String>.from(
          request.headers,
        );
        if (request.url.host == 'audio.example.com') {
          return http.Response(
            '',
            302,
            headers: <String, String>{
              'location': 'https://media.cdn.example.com/final',
            },
          );
        }
        if (request.url.path == '/loop') {
          final next = (int.parse(request.url.queryParameters['n'] ?? '0')) + 1;
          return http.Response(
            '',
            302,
            headers: <String, String>{
              'location': 'https://media.cdn.example.com/loop?n=$next',
            },
          );
        }
        return http.Response('ok', 200);
      });

      final executor = OutboundHttpExecutor(directClient: directClient);
      addTearDown(executor.close);

      final result = await executor.execute(
        url: 'https://audio.example.com/start',
        headers: const <String, String>{
          'Authorization': 'Bearer secret-token',
          'Cookie': 'sid=secret',
          'X-Api-Key': 'api-key',
          'Accept': 'application/json',
        },
        allowedHosts: const <String>['audio.example.com', '*.cdn.example.com'],
        jpProxyPolicy: JpProxyPolicy.never,
        maxBytes: 4096,
      );
      expect(result.statusCode, equals(200));
      final redirectedHeaders =
          observedHeaders['https://media.cdn.example.com/final']!;
      final lowerKeys = redirectedHeaders.keys
          .map((key) => key.toLowerCase())
          .toSet();
      expect(lowerKeys.contains('authorization'), isFalse);
      expect(lowerKeys.contains('cookie'), isFalse);
      expect(lowerKeys.contains('x-api-key'), isFalse);
      expect(redirectedHeaders['Accept'], equals('application/json'));

      await expectLater(
        executor.execute(
          url: 'https://media.cdn.example.com/loop?n=0',
          allowedHosts: const <String>['*.cdn.example.com'],
          jpProxyPolicy: JpProxyPolicy.never,
          maxBytes: 4096,
        ),
        throwsA(isA<UpstreamError>()),
      );
    },
  );

  test('enforces jpProxyPolicy never, fallback403451, and always', () async {
    var directHits = 0;
    var proxyHits = 0;
    final directClient = MockClient((_) async {
      directHits += 1;
      return http.Response('geo-blocked', 451);
    });
    final proxyClient = MockClient((_) async {
      proxyHits += 1;
      return http.Response('via-jp-proxy', 200);
    });

    final withProxy = OutboundHttpExecutor(
      jpProxyUri: Uri.parse('http://jp-proxy.example.com:8118'),
      directClient: directClient,
      proxyClient: proxyClient,
      dnsLookup: (_) async => <InternetAddress>[
        InternetAddress('93.184.216.34'),
      ],
    );
    addTearDown(withProxy.close);

    final neverResult = await withProxy.execute(
      url: 'https://audio.example.com/item',
      allowedHosts: const <String>['audio.example.com'],
      jpProxyPolicy: JpProxyPolicy.never,
      maxBytes: 4096,
    );
    expect(neverResult.statusCode, equals(451));
    expect(directHits, equals(1));
    expect(proxyHits, equals(0));

    final fallbackResult = await withProxy.execute(
      url: 'https://audio.example.com/item',
      allowedHosts: const <String>['audio.example.com'],
      jpProxyPolicy: JpProxyPolicy.fallback403451,
      maxBytes: 4096,
    );
    expect(fallbackResult.statusCode, equals(200));
    expect(utf8.decode(fallbackResult.bodyBytes), equals('via-jp-proxy'));
    expect(directHits, equals(2));
    expect(proxyHits, equals(1));

    final alwaysResult = await withProxy.execute(
      url: 'https://audio.example.com/item',
      allowedHosts: const <String>['audio.example.com'],
      jpProxyPolicy: JpProxyPolicy.always,
      maxBytes: 4096,
    );
    expect(alwaysResult.statusCode, equals(200));
    expect(directHits, equals(2));
    expect(proxyHits, equals(2));

    final withoutProxy = OutboundHttpExecutor(directClient: directClient);
    addTearDown(withoutProxy.close);
    await expectLater(
      withoutProxy.execute(
        url: 'https://audio.example.com/item',
        allowedHosts: const <String>['audio.example.com'],
        jpProxyPolicy: JpProxyPolicy.always,
        maxBytes: 4096,
      ),
      throwsA(isA<ServiceUnavailableError>()),
    );
  });

  test('terminates runaway JavaScript loop at operation deadline', () async {
    final package = const PxPackageLoader().loadBytes(
      buildPxZip(
        manifest: sampleManifest(),
        script: 'function browse() { while (true) {} }',
      ),
    );
    final executor = OutboundHttpExecutor(
      directClient: MockClient((_) async => http.Response('', 200)),
    );
    addTearDown(executor.close);
    final runtime = PxExtensionRuntime(
      httpExecutor: executor,
      limits: JsRuntimeLimits.defaults(
        memoryLimitBytes: 16 * 1024 * 1024,
        maxStackBytes: 256 * 1024,
        operationDeadline: const Duration(milliseconds: 150),
      ),
    );

    await expectLater(
      runtime.browse(extensionKey: 'ext-loop', package: package),
      throwsA(
        isA<UpstreamError>().having(
          (error) => error.code,
          'code',
          equals('extension_timeout'),
        ),
      ),
    );
  });

  test('fails closed on proxy hops when DNS returns empty, error, or non-public IP (including redirects)', () async {
    var proxyHits = 0;
    final proxyClient = MockClient((_) async {
      proxyHits += 1;
      return http.Response('should-not-hit', 200);
    });
    final direct451Client = MockClient((_) async => http.Response('', 451));

    final emptyDnsExecutor = OutboundHttpExecutor(
      jpProxyUri: Uri.parse('http://jp-proxy.example.com:8118'),
      directClient: direct451Client,
      proxyClient: proxyClient,
      dnsLookup: (_) async => const <InternetAddress>[],
    );
    addTearDown(emptyDnsExecutor.close);
    await expectLater(
      emptyDnsExecutor.execute(
        url: 'https://audio.example.com/item',
        allowedHosts: const <String>['audio.example.com'],
        jpProxyPolicy: JpProxyPolicy.always,
        maxBytes: 4096,
      ),
      throwsA(isA<ForbiddenError>()),
    );
    await expectLater(
      emptyDnsExecutor.execute(
        url: 'https://audio.example.com/item',
        allowedHosts: const <String>['audio.example.com'],
        jpProxyPolicy: JpProxyPolicy.fallback403451,
        maxBytes: 4096,
      ),
      throwsA(isA<ForbiddenError>()),
    );

    final failingDnsExecutor = OutboundHttpExecutor(
      jpProxyUri: Uri.parse('http://jp-proxy.example.com:8118'),
      directClient: direct451Client,
      proxyClient: proxyClient,
      dnsLookup: (_) async => throw const SocketException('NXDOMAIN'),
    );
    addTearDown(failingDnsExecutor.close);
    await expectLater(
      failingDnsExecutor.execute(
        url: 'https://audio.example.com/item',
        allowedHosts: const <String>['audio.example.com'],
        jpProxyPolicy: JpProxyPolicy.always,
        maxBytes: 4096,
      ),
      throwsA(isA<ForbiddenError>()),
    );

    final mixedIpExecutor = OutboundHttpExecutor(
      jpProxyUri: Uri.parse('http://jp-proxy.example.com:8118'),
      directClient: direct451Client,
      proxyClient: proxyClient,
      dnsLookup: (_) async => <InternetAddress>[
        InternetAddress('93.184.216.34'),
        InternetAddress('10.0.0.5'),
      ],
    );
    addTearDown(mixedIpExecutor.close);
    await expectLater(
      mixedIpExecutor.execute(
        url: 'https://audio.example.com/item',
        allowedHosts: const <String>['audio.example.com'],
        jpProxyPolicy: JpProxyPolicy.always,
        maxBytes: 4096,
      ),
      throwsA(isA<ForbiddenError>()),
    );
    expect(proxyHits, equals(0));

    final redirectProxyClient = MockClient((http.Request request) async {
      proxyHits += 1;
      return http.Response(
        '',
        302,
        headers: const <String, String>{
          'location': 'https://rebind.cdn.example.com/internal',
        },
      );
    });
    final rebindExecutor = OutboundHttpExecutor(
      jpProxyUri: Uri.parse('http://jp-proxy.example.com:8118'),
      proxyClient: redirectProxyClient,
      dnsLookup: (String host) async {
        if (host == 'rebind.cdn.example.com') {
          return <InternetAddress>[InternetAddress('169.254.169.254')];
        }
        return <InternetAddress>[InternetAddress('93.184.216.34')];
      },
    );
    addTearDown(rebindExecutor.close);
    await expectLater(
      rebindExecutor.execute(
        url: 'https://audio.example.com/start',
        allowedHosts: const <String>['audio.example.com', '*.cdn.example.com'],
        jpProxyPolicy: JpProxyPolicy.always,
        maxBytes: 4096,
      ),
      throwsA(isA<ForbiddenError>()),
    );
    expect(proxyHits, equals(1));

    var targetLookupCalls = 0;
    final literalIpExecutor = OutboundHttpExecutor(
      jpProxyUri: Uri.parse('http://jp-proxy.example.com:8118'),
      proxyClient: MockClient((_) async => http.Response('ok', 200)),
      dnsLookup: (String host) async {
        if (host == 'jp-proxy.example.com') {
          return <InternetAddress>[InternetAddress('93.184.216.34')];
        }
        targetLookupCalls += 1;
        throw const SocketException('should not be called');
      },
    );
    addTearDown(literalIpExecutor.close);
    final literalResult = await literalIpExecutor.execute(
      url: 'https://93.184.216.34/public',
      allowedHosts: const <String>['93.184.216.34'],
      jpProxyPolicy: JpProxyPolicy.always,
      maxBytes: 4096,
    );
    expect(literalResult.statusCode, equals(200));
    expect(targetLookupCalls, equals(0));
  });

  test('supports @phonarr/sdk fetch(url, init), frozen response, json/text, and options entrypoints', () async {
    const sdkScript = r'''
async function browse(options) {
  const effectiveSort = options?.sort ?? options?.filters?.sort ?? 'default';
  const response = await phonarrHost.fetch(
    'https://audio.example.com/sdk/browse?sort=' + encodeURIComponent(effectiveSort) + '&page=' + options.page,
    { method: 'GET', headers: { Accept: 'application/json' } }
  );
  const frozenOk = Object.isFrozen(response) && Object.isFrozen(response.headers);
  const data = await response.json();
  const rawText = await response.text();
  const badRes = await phonarrHost.fetch('https://audio.example.com/sdk/bad-json');
  let jsonRejected = false;
  try {
    await badRes.json();
  } catch (_) {
    jsonRejected = true;
  }
  return {
    page: options.page,
    pageSize: 1,
    totalCount: 1,
    hasMore: false,
    items: [
      {
        providerId: 'example.audio',
        externalId: data.id,
        title: data.title + ':' + frozenOk + ':' + (rawText.length > 0) + ':' + jsonRejected,
        contentRating: 'safe',
      }
    ],
  };
}

async function search(query, options) {
  const response = await phonarrHost.fetch(
    'https://audio.example.com/sdk/search?q=' + encodeURIComponent(query) + '&page=' + options.page + '&tag=' + encodeURIComponent(options.filters.tag || ''),
    { method: 'GET' }
  );
  return await response.json();
}

async function getDownloadPlan(externalId) {
  const response = await phonarrHost.fetch('https://audio.example.com/sdk/plan/' + encodeURIComponent(externalId));
  return await response.json();
}
''';
    final package = const PxPackageLoader().loadBytes(
      buildPxZip(manifest: sampleManifest(), script: sdkScript),
    );
    final executor = OutboundHttpExecutor(
      directClient: MockClient((http.Request request) async {
        if (request.url.path == '/sdk/browse') {
          expect(request.headers['Accept'], equals('application/json'));
          expect(request.url.queryParameters['sort'], equals('asc'));
          return http.Response(
            jsonEncode(<String, Object?>{'id': 'SDK1', 'title': 'Works'}),
            200,
          );
        }
        if (request.url.path == '/sdk/bad-json') {
          return http.Response('not-json', 200);
        }
        if (request.url.path == '/sdk/search') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'page': 3,
              'pageSize': 1,
              'totalCount': 1,
              'hasMore': false,
              'items': <Object?>[
                <String, Object?>{
                  'providerId': 'example.audio',
                  'externalId': 'SDK2',
                  'title':
                      '${request.url.queryParameters['q']}:${request.url.queryParameters['tag']}',
                  'contentRating': 'safe',
                },
              ],
            }),
            200,
          );
        }
        if (request.url.path == '/sdk/plan/SDK2') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'kind': 'file_tree',
              'files': <Object?>[
                <String, Object?>{
                  'relativePath': 'audio/01.flac',
                  'url': 'https://media.cdn.example.com/01.flac',
                  'headers': const <String, String>{},
                },
              ],
            }),
            200,
          );
        }
        return http.Response('missing', 404);
      }),
    );
    addTearDown(executor.close);
    final runtime = PxExtensionRuntime(httpExecutor: executor);

    // Omitting sort lets filters.sort fallback work cleanly.
    final browsePage = await runtime.browse(
      extensionKey: 'ext-sdk',
      package: package,
      page: 2,
      filters: const <String, Object?>{'sort': 'asc'},
    );
    expect(browsePage.items.single.title, equals('Works:true:true:true'));

    final searchPage = await runtime.search(
      extensionKey: 'ext-sdk',
      package: package,
      query: 'rain',
      page: 3,
      filters: const <String, Object?>{'tag': 'healing'},
    );
    expect(searchPage.items.single.title, equals('rain:healing'));

    final plan = await runtime.getDownloadPlan(
      extensionKey: 'ext-sdk',
      package: package,
      externalId: 'SDK2',
    );
    expect(plan, isA<FileTreeDownloadPlan>());
  });

  test(
    'rejects download plans exceeding maxPlanEntries or maxPlanTotalBytes',
    () async {
      const oversizedPlanScript = r'''
function getDownloadPlan(externalId) {
  if (externalId === 'too-many-volumes') {
    return {
      kind: 'archive',
      volumes: Array.from({ length: 2001 }, (_, index) => ({
        url: 'https://media.cdn.example.com/v' + index + '.zip',
        filename: 'v' + index + '.zip',
        sizeBytes: 1,
      })),
    };
  }
  if (externalId === 'too-many-files') {
    return {
      kind: 'file_tree',
      files: Array.from({ length: 2001 }, (_, index) => ({
        relativePath: 'tracks/' + index + '.flac',
        url: 'https://media.cdn.example.com/f' + index + '.flac',
        sizeBytes: 1,
      })),
    };
  }
  if (externalId === 'oversized-archive-total') {
    return {
      kind: 'archive',
      volumes: [
        {
          url: 'https://media.cdn.example.com/part1.zip',
          filename: 'part1.zip',
          sizeBytes: 5 * 1024 * 1024 * 1024,
        },
        {
          url: 'https://media.cdn.example.com/part2.zip',
          filename: 'part2.zip',
          sizeBytes: 4 * 1024 * 1024 * 1024,
        },
      ],
    };
  }
  if (externalId === 'oversized-tree-total') {
    return {
      kind: 'file_tree',
      files: [
        {
          relativePath: 'tracks/01.flac',
          url: 'https://media.cdn.example.com/01.flac',
          sizeBytes: 8 * 1024 * 1024 * 1024,
        },
        {
          relativePath: 'tracks/02.flac',
          url: 'https://media.cdn.example.com/02.flac',
          sizeBytes: 1,
        },
      ],
    };
  }
  return {
    kind: 'file_tree',
    files: [
      {
        relativePath: 'tracks/overflow.flac',
        url: 'https://media.cdn.example.com/overflow.flac',
        sizeBytes: Number.MAX_SAFE_INTEGER,
      },
    ],
  };
}
''';
      final package = const PxPackageLoader().loadBytes(
        buildPxZip(manifest: sampleManifest(), script: oversizedPlanScript),
      );
      final executor = OutboundHttpExecutor(
        directClient: MockClient((_) async => http.Response('', 200)),
      );
      addTearDown(executor.close);
      final runtime = PxExtensionRuntime(httpExecutor: executor);

      for (final id in const <String>[
        'too-many-volumes',
        'too-many-files',
        'oversized-archive-total',
        'oversized-tree-total',
        'overflow-total',
      ]) {
        await expectLater(
          runtime.getDownloadPlan(
            extensionKey: 'ext-limits',
            package: package,
            externalId: id,
          ),
          throwsA(
            isA<UpstreamError>().having(
              (error) => error.message,
              'message',
              contains('exceeds maximum'),
            ),
          ),
          reason: 'Expected download plan "$id" to be rejected',
        );
      }
    },
  );

  test('executes esbuild-style IIFE fixture ending in trailing function assignment', () async {
    const iifeScript = r'''
var __ext = (() => {
  var __export = {};
  async function browse(options) {
    const sort = encodeURIComponent((options && options.sort) || 'newest');
    const page = (options && options.page) || 1;
    const tag = encodeURIComponent((options && options.filters && options.filters.tag) || '');
    const response = await phonarrHost.fetch(
      'https://api.example.com/api/works?sort=' + sort + '&page=' + page + '&tag=' + tag,
      { method: 'GET', headers: { Accept: 'application/json' } }
    );
    const data = await response.json();
    return {
      items: data.works.map((work) => ({
        providerId: 'example.iife',
        externalId: work.id,
        title: work.title,
        creators: work.creators,
        tags: work.tags,
        language: work.language,
        contentRating: 'safe',
      })),
      hasMore: Boolean(data.hasMore),
    };
  }
  async function search(query, options) {
    const page = (options && options.page) || 1;
    const tag = encodeURIComponent((options && options.filters && options.filters.tag) || '');
    const response = await phonarrHost.fetch(
      'https://api.example.com/api/search?q=' + encodeURIComponent(query) + '&page=' + page + '&tag=' + tag,
      { method: 'GET', headers: { Accept: 'application/json' } }
    );
    const data = await response.json();
    return {
      items: data.works.map((work) => ({
        providerId: 'example.iife',
        externalId: work.id,
        title: work.title,
        creators: work.creators,
        tags: work.tags,
        language: work.language,
        contentRating: 'safe',
      })),
      hasMore: Boolean(data.hasMore),
    };
  }
  async function getWorkDetail(externalId) {
    const response = await phonarrHost.fetch(
      'https://api.example.com/api/work/' + encodeURIComponent(externalId),
      { method: 'GET' }
    );
    const work = await response.json();
    return {
      providerId: 'example.iife',
      externalId: work.id,
      canonicalUrl: 'https://api.example.com/works/' + work.id,
      title: work.title,
      creators: work.creators,
      tags: work.tags,
      language: work.language,
      contentRating: 'safe',
      description: work.summary,
      unitCount: work.trackCount,
    };
  }
  async function getDownloadPlan(externalId) {
    const response = await phonarrHost.fetch(
      'https://api.example.com/api/tracks/' + encodeURIComponent(externalId),
      { method: 'GET' }
    );
    const data = await response.json();
    return {
      kind: 'file_tree',
      files: data.files,
    };
  }
  __export.browse = browse;
  __export.search = search;
  __export.getWorkDetail = getWorkDetail;
  __export.getDownloadPlan = getDownloadPlan;
  return __export;
})();
globalThis.browse = __ext.browse;
globalThis.search = __ext.search;
globalThis.getWorkDetail = __ext.getWorkDetail;
globalThis.getDownloadPlan = __ext.getDownloadPlan;''';

    final package = const PxPackageLoader().loadBytes(
      buildPxZip(
        manifest: sampleManifest(
          id: 'example.iife',
          baseUrl: 'https://api.example.com',
          allowedHosts: const <String>['api.example.com', 'cdn.example.com'],
        ),
        script: iifeScript,
      ),
    );
    final sampleWork = <String, Object?>{
      'id': 'WORK-101',
      'title': 'Test Rain Work',
      'creators': <String>['Test Circle', 'VA One'],
      'tags': <String>['rain'],
      'language': 'ja',
    };
    final executor = OutboundHttpExecutor(
      directClient: MockClient((http.Request request) async {
        if (request.url.path == '/api/works') {
          expect(request.url.queryParameters['sort'], equals('asc'));
          expect(request.url.queryParameters['page'], equals('2'));
          expect(request.url.queryParameters['tag'], equals('ambient'));
          expect(request.headers['Accept'], equals('application/json'));
          return http.Response(
            jsonEncode(<String, Object?>{
              'works': <Object?>[sampleWork],
              'hasMore': false,
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        }
        if (request.url.path == '/api/search') {
          expect(request.url.queryParameters['q'], equals('rain'));
          expect(request.url.queryParameters['page'], equals('3'));
          expect(request.url.queryParameters['tag'], equals('sleep'));
          return http.Response(
            jsonEncode(<String, Object?>{
              'works': <Object?>[sampleWork],
              'hasMore': true,
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        }
        if (request.url.path == '/api/work/WORK-101') {
          return http.Response(
            jsonEncode(<String, Object?>{
              ...sampleWork,
              'summary': 'A relaxing rain recording.',
              'trackCount': 1,
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        }
        if (request.url.path == '/api/tracks/WORK-101') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'files': <Object?>[
                <String, Object?>{
                  'relativePath': 'FLAC/01.flac',
                  'url': 'https://cdn.example.com/WORK-101/01.flac',
                  'sizeBytes': 2048,
                },
              ],
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        }
        return http.Response('not found', 404);
      }),
    );
    addTearDown(executor.close);
    final runtime = PxExtensionRuntime(httpExecutor: executor);

    final browsePage = await runtime.browse(
      extensionKey: 'example.iife',
      package: package,
      sort: 'asc',
      page: 2,
      filters: const <String, Object?>{'tag': 'ambient'},
    );
    expect(browsePage.items.single.externalId, equals('WORK-101'));
    expect(browsePage.hasMore, isFalse);

    final searchPage = await runtime.search(
      extensionKey: 'example.iife',
      package: package,
      query: 'rain',
      page: 3,
      filters: const <String, Object?>{'tag': 'sleep'},
    );
    expect(searchPage.items.single.title, equals('Test Rain Work'));
    expect(searchPage.hasMore, isTrue);

    final detail = await runtime.getWorkDetail(
      extensionKey: 'example.iife',
      package: package,
      externalId: 'WORK-101',
    );
    expect(detail.description, equals('A relaxing rain recording.'));

    final plan = await runtime.getDownloadPlan(
      extensionKey: 'example.iife',
      package: package,
      externalId: 'WORK-101',
    );
    expect(plan, isA<FileTreeDownloadPlan>());
    expect(
      (plan as FileTreeDownloadPlan).files.single.relativePath,
      equals('FLAC/01.flac'),
    );
  });

  test('enforces per-invocation maxTotalFetches and maxConcurrentFetches semaphore', () async {
    const fetchBurstScript = r'''
async function search(query) {
  const count = Number(query);
  const results = await Promise.all(
    Array.from({ length: count }, (_, index) =>
      phonarrHost.fetch('https://audio.example.com/item/' + index)
        .then((res) => res.text())
        .catch((err) => 'ERR:' + ((err && err.details && err.details.code) || 'unknown'))
    )
  );
  return {
    items: results.map((value, index) => ({
      providerId: 'example.audio',
      externalId: 'f-' + index,
      title: value,
      contentRating: 'safe',
    })),
    hasMore: false,
  };
}
''';
    var activeCount = 0;
    var peakActiveCount = 0;
    final releaseFirstBatch = Completer<void>();
    var released = false;
    final package = const PxPackageLoader().loadBytes(
      buildPxZip(manifest: sampleManifest(), script: fetchBurstScript),
    );
    final executor = OutboundHttpExecutor(
      directClient: MockClient((http.Request request) async {
        activeCount += 1;
        if (activeCount > peakActiveCount) {
          peakActiveCount = activeCount;
        }
        try {
          if (activeCount == 2 && !released) {
            released = true;
            releaseFirstBatch.complete();
          }
          if (!released) {
            await releaseFirstBatch.future;
          }
          return http.Response('ok:${request.url.path}', 200);
        } finally {
          activeCount -= 1;
        }
      }),
    );
    addTearDown(executor.close);
    final runtime = PxExtensionRuntime(
      httpExecutor: executor,
      maxTotalFetches: 5,
      maxConcurrentFetches: 2,
    );

    final page = await runtime.search(
      extensionKey: 'ext-budget',
      package: package,
      query: '7',
    );
    expect(peakActiveCount, lessThanOrEqualTo(2));
    final titles = page.items.map((item) => item.title).toList();
    expect(titles.where((title) => title.startsWith('ok:')).length, equals(5));
    expect(
      titles.where((title) => title == 'ERR:fetch_limit_exceeded').length,
      equals(2),
    );

    expect(
      () => PxExtensionRuntime(httpExecutor: executor, maxTotalFetches: 0),
      throwsA(isA<ArgumentError>()),
    );
    expect(
      () => PxExtensionRuntime(httpExecutor: executor, maxConcurrentFetches: 0),
      throwsA(isA<ArgumentError>()),
    );
  });

  test('ExtensionCookieJar enforces Secure flag, rejects control chars, and proxy preserves multi-value Set-Cookie', () async {
    final jar = ExtensionCookieJar();
    jar.recordSetCookies('audio.example.com', const <String>[
      'secure_sid=s1; Path=/; Secure',
      'plain_sid=p1; Path=/',
      'bad_cr=x\r\nInjected: 1; Path=/',
      'bad_lf=x\n; Path=/',
      'bad_nul=x\x00; Path=/',
      'bad\rname=val; Path=/',
    ]);
    expect(
      jar.headerForHost('audio.example.com', isHttps: false),
      equals('plain_sid=p1'),
    );
    expect(
      jar.headerForHost('audio.example.com', isHttps: true),
      equals('secure_sid=s1; plain_sid=p1'),
    );

    String? secondRequestCookieHeader;
    var requestCount = 0;
    final proxyServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => proxyServer.close(force: true));
    proxyServer.listen((HttpRequest request) async {
      requestCount += 1;
      if (requestCount == 1) {
        request.response.headers.add(
          HttpHeaders.setCookieHeader,
          'session=abc; Max-Age=604800; Path=/; Secure',
        );
        request.response.headers.add(
          HttpHeaders.setCookieHeader,
          'prefs=a,b=c; Path=/',
        );
        request.response.write('first');
      } else {
        secondRequestCookieHeader = request.headers.value(
          HttpHeaders.cookieHeader,
        );
        request.response.write('second');
      }
      await request.response.close();
    });

    final executor = OutboundHttpExecutor(
      jpProxyUri: Uri.parse('http://proxy.example.com:${proxyServer.port}'),
      dnsLookup: (_) async => <InternetAddress>[
        InternetAddress('93.184.216.34'),
      ],
      socketConnector: (_, port, {timeout}) =>
          Socket.connect(InternetAddress.loopbackIPv4, port, timeout: timeout),
    );
    addTearDown(executor.close);
    final proxyJar = ExtensionCookieJar();

    final firstResult = await executor.execute(
      url: 'http://audio.example.com/step1',
      allowedHosts: const <String>['audio.example.com'],
      jpProxyPolicy: JpProxyPolicy.always,
      maxBytes: 4096,
      cookieJar: proxyJar,
    );
    expect(firstResult.statusCode, equals(200));
    expect(
      proxyJar.headerForHost('audio.example.com', isHttps: true),
      equals('session=abc; prefs=a,b=c'),
    );
    expect(
      proxyJar.headerForHost('audio.example.com', isHttps: false),
      equals('prefs=a,b=c'),
    );

    final secondResult = await executor.execute(
      url: 'http://audio.example.com/step2',
      allowedHosts: const <String>['audio.example.com'],
      jpProxyPolicy: JpProxyPolicy.always,
      maxBytes: 4096,
      cookieJar: proxyJar,
    );
    expect(secondResult.statusCode, equals(200));
    expect(secondRequestCookieHeader, equals('prefs=a,b=c'));
  });

  test('ExtensionCookieJar honors Max-Age<=0 and past Expires and rejects https proxy URIs', () {
    final now = DateTime.utc(2026, 12, 26, 4, 0, 0);
    final jar = ExtensionCookieJar();
    jar.recordSetCookies('audio.example.com', <String>[
      'keep=1; Max-Age=60',
      'delete_me=2; Max-Age=60',
      'past=3; Expires=${HttpDate.format(now.subtract(const Duration(minutes: 5)))}',
    ], now: now);
    expect(
      jar.headerForHost('audio.example.com', now: now),
      equals('keep=1; delete_me=2'),
    );

    jar.recordSetCookies('audio.example.com', const <String>[
      'delete_me=expired; Max-Age=0',
    ], now: now);
    expect(jar.headerForHost('audio.example.com', now: now), equals('keep=1'));
    expect(
      jar.headerForHost(
        'audio.example.com',
        now: now.add(const Duration(seconds: 61)),
      ),
      isNull,
    );

    expect(
      () => validateProxyUri('ftp://proxy.example.com:8888'),
      throwsA(isA<ValidationError>()),
    );
    expect(
      () => validateProxyUri('http://127.0.0.1:8888'),
      throwsA(isA<ForbiddenError>()),
    );
    expect(
      () => validateProxyUri('http://proxy.internal:8888'),
      throwsA(isA<ForbiddenError>()),
    );
    expect(
      validateProxyUri('http://proxy.example.com:8888').host,
      equals('proxy.example.com'),
    );
    expect(
      validateProxyUri('https://proxy.example.com:8888').scheme,
      equals('https'),
    );
  });

  test(
    'PxExtensionRuntime rejects settings nested deeper than 16 levels',
    () async {
      Map<String, Object?> nested = <String, Object?>{'leaf': 'ok'};
      for (var depth = 0; depth < 18; depth++) {
        nested = <String, Object?>{'child': nested};
      }
      final executor = OutboundHttpExecutor();
      addTearDown(executor.close);
      final runtime = PxExtensionRuntime(httpExecutor: executor);
      final archive = const PxPackageLoader().loadBytes(
        buildPxZip(
          manifest: sampleManifest(id: 'depth-test'),
          script: 'function browse() { return { items: [], hasMore: false }; }',
        ),
      );
      await expectLater(
        runtime.browse(
          extensionKey: 'depth-test',
          package: archive,
          settings: nested,
        ),
        throwsA(isA<ValidationError>()),
      );
    },
  );

  test('PxExtensionRuntime registers secret-like settings as ephemeral redacted values', () async {
    final redactor = SecretRedactor();
    final executor = OutboundHttpExecutor();
    addTearDown(executor.close);
    final runtime = PxExtensionRuntime(
      httpExecutor: executor,
      redactor: redactor,
    );
    final archive = const PxPackageLoader().loadBytes(
      buildPxZip(
        manifest: sampleManifest(id: 'redact-test'),
        script: r'''
function browse() {
  const s = phonarrHost.getSettings();
  throw new Error(
    'leak ' +
      s.apiKey +
      ' and ' +
      s.nested.sessionCookie +
      ' and ' +
      s.cookies[0] +
      ' and ' +
      s.authTokens.access
  );
}
''',
      ),
    );
    await expectLater(
      runtime.browse(
        extensionKey: 'redact-test',
        package: archive,
        settings: const <String, Object?>{
          'apiKey': 'ephemeral-api-key-12345',
          'nested': <String, Object?>{
            'sessionCookie': 'ephemeral-cookie-value-98765',
          },
          'cookies': <String>['sid=secret123'],
          'authTokens': <String, Object?>{'access': 'eyJ-nested-token-value'},
        },
      ),
      throwsA(
        isA<UpstreamError>().having(
          (error) => error.message,
          'message',
          allOf(
            isNot(contains('ephemeral-api-key-12345')),
            isNot(contains('ephemeral-cookie-value-98765')),
            isNot(contains('sid=secret123')),
            isNot(contains('eyJ-nested-token-value')),
            contains('[REDACTED]'),
          ),
        ),
      ),
    );
  });

  test('PxExtensionRuntime rejects duplicate case-insensitive relativePath in file_tree download plan', () async {
    const duplicatePlanScript = r'''
function getDownloadPlan() {
  return {
    kind: 'file_tree',
    files: [
      {
        relativePath: 'tracks/01.flac',
        url: 'https://media.cdn.example.com/01a.flac',
      },
      {
        relativePath: 'tracks/01.FLAC',
        url: 'https://media.cdn.example.com/01b.flac',
      },
    ],
  };
}
''';
    final executor = OutboundHttpExecutor();
    addTearDown(executor.close);
    final runtime = PxExtensionRuntime(httpExecutor: executor);
    final archive = const PxPackageLoader().loadBytes(
      buildPxZip(
        manifest: sampleManifest(id: 'dup-plan'),
        script: duplicatePlanScript,
      ),
    );

    await expectLater(
      runtime.getDownloadPlan(
        extensionKey: 'dup-plan',
        package: archive,
        externalId: 'w1',
      ),
      throwsA(
        isA<UpstreamError>().having(
          (error) => error.message,
          'message',
          contains('duplicate relativePath'),
        ),
      ),
    );
  });

  test('PxExtensionRuntime does not redact short or generic enum values under secret-like keys', () async {
    final redactor = SecretRedactor();
    final executor = OutboundHttpExecutor();
    addTearDown(executor.close);
    final runtime = PxExtensionRuntime(
      httpExecutor: executor,
      redactor: redactor,
    );
    final archive = const PxPackageLoader().loadBytes(
      buildPxZip(
        manifest: sampleManifest(id: 'enum-safe'),
        script: r'''
function browse() {
  const s = phonarrHost.getSettings();
  throw new Error('scheme=' + s.authToken + ' short=' + s.cookieCode + ' meta=' + s.tokenType);
}
''',
      ),
    );

    await expectLater(
      runtime.browse(
        extensionKey: 'enum-safe',
        package: archive,
        settings: const <String, Object?>{
          'authToken': 'Bearer',
          'cookieCode': 'abc',
          'tokenType': 'session-token-type',
        },
      ),
      throwsA(
        isA<UpstreamError>().having(
          (error) => error.message,
          'message',
          allOf(
            contains('scheme=Bearer'),
            contains('short=abc'),
            contains('meta=session-token-type'),
          ),
        ),
      ),
    );
  });
}
