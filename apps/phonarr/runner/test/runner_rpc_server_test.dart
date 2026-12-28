import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:phonarr_runner/phonarr_runner.dart';
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';
import 'test_zip_builder.dart';

const String _rpcScript = r'''
function browse(options) {
  const sort = (options && options.sort) || '';
  const page = (options && options.page) || 1;
  const filters = (options && options.filters) || {};
  const suffix = (filters.query ? ' q=' + filters.query : '') + (filters.limit ? ' l=' + filters.limit : '');
  return {
    items: [
      {
        providerId: 'example.audio',
        externalId: 'B1',
        title: 'Browse ' + sort + ' p' + page + suffix,
        contentRating: 'safe',
      }
    ],
    hasMore: false,
  };
}

function search(query, options) {
  return {
    items: [
      {
        providerId: 'example.audio',
        externalId: 'S1',
        title: 'Search ' + query,
        contentRating: 'safe',
      }
    ],
    hasMore: false,
  };
}

function getWorkDetail(externalId) {
  return {
    providerId: 'example.audio',
    externalId: externalId,
    title: 'Work ' + externalId,
    contentRating: 'safe',
  };
}

function getDownloadPlan(externalId) {
  return {
    kind: 'archive',
    volumes: [
      {
        url: 'https://media.cdn.example.com/' + externalId + '.zip',
        filename: externalId + '.zip',
      }
    ],
  };
}
''';

void main() {
  const runnerToken = 'super-secret-runner-token-value';
  late Directory tempDirectory;
  late OutboundHttpExecutor executor;
  late RunnerRpcServer server;
  late Uri baseUri;
  late http.Client client;

  final pngBytes = Uint8List.fromList(<int>[
    0x89,
    0x50,
    0x4E,
    0x47,
    0x0D,
    0x0A,
    0x1A,
    0x0A,
    0x00,
    0x00,
  ]);

  setUp(() async {
    tempDirectory = await createPackageTestTempDir('phonarr_rpc_');
    executor = OutboundHttpExecutor(
      directClient: MockClient((http.Request request) async {
        if (request.url.path == '/cover.png') {
          return http.Response.bytes(
            pngBytes,
            200,
            headers: const <String, String>{'content-type': 'text/plain'},
          );
        }
        return http.Response.bytes(
          utf8.encode('<svg></svg>'),
          200,
          headers: const <String, String>{'content-type': 'image/svg+xml'},
        );
      }),
    );
    server = RunnerRpcServer(
      runnerToken: runnerToken,
      stageStore: ArtifactStageStore(stageDirectory: tempDirectory),
      extensionRuntime: PxExtensionRuntime(httpExecutor: executor),
      mediaFetcher: RunnerMediaFetcher(httpExecutor: executor),
    );
    final httpServer = await server.start(bindHost: '127.0.0.1', port: 0);
    baseUri = Uri.parse('http://127.0.0.1:${httpServer.port}');
    client = http.Client();
  });

  tearDown(() async {
    client.close();
    await server.close(force: true);
    executor.close();
    if (await tempDirectory.exists()) {
      await tempDirectory.delete(recursive: true);
    }
  });

  Map<String, String> authJsonHeaders() => const <String, String>{
    'x-runner-token': runnerToken,
    'content-type': 'application/json',
  };

  test(
    'GET /healthz is unauthenticated, returns ok, and disables autoCompress',
    () async {
      final response = await client.get(
        baseUri.resolve('/healthz'),
        headers: const <String, String>{'accept-encoding': 'gzip'},
      );
      expect(response.statusCode, equals(200));
      expect(response.headers['content-encoding'], isNull);
      expect(
        jsonDecode(response.body),
        equals(<String, Object?>{'status': 'ok'}),
      );
      expect(response.headers['x-content-type-options'], equals('nosniff'));
    },
  );

  test('all /rpc/v1 routes require valid X-Runner-Token', () async {
    final routes = <(String, String)>[
      ('POST', '/rpc/v1/artifacts/stage'),
      ('DELETE', '/rpc/v1/artifacts/test_id'),
      ('POST', '/rpc/v1/sessions/browse'),
      ('POST', '/rpc/v1/sessions/search'),
      ('POST', '/rpc/v1/sessions/item'),
      ('POST', '/rpc/v1/sessions/download_plan'),
      ('POST', '/rpc/v1/media/fetch'),
    ];

    for (final (method, route) in routes) {
      final missingRequest = http.Request(method, baseUri.resolve(route));
      final missingResponse = await http.Response.fromStream(
        await client.send(missingRequest),
      );
      expect(
        missingResponse.statusCode,
        equals(401),
        reason: '$method $route must reject missing token',
      );
      expect(missingResponse.body, isNot(contains(runnerToken)));
      expect(missingResponse.headers['cache-control'], equals('no-store'));

      final wrongRequest = http.Request(method, baseUri.resolve(route))
        ..headers['x-runner-token'] = 'wrong-token';
      final wrongResponse = await http.Response.fromStream(
        await client.send(wrongRequest),
      );
      expect(
        wrongResponse.statusCode,
        equals(401),
        reason: '$method $route must reject invalid token',
      );
    }
  });

  test(
    'serves full stage, session, media fetch, and delete lifecycle',
    () async {
      final pxBytes = buildPxZip(
        manifest: sampleManifest(),
        script: _rpcScript,
      );
      final stagePayload = StageArtifactRequest(
        ecosystem: 'phonarr',
        artifactId: 'example.audio',
        expectedSha256: sha256.convert(pxBytes).toString(),
        base64Bytes: base64Encode(pxBytes),
      );

      final stageResponse = await client.post(
        baseUri.resolve('/rpc/v1/artifacts/stage'),
        headers: authJsonHeaders(),
        body: jsonEncode(stagePayload.toJson()),
      );
      expect(stageResponse.statusCode, equals(200));
      final staged = StageArtifactResponse.fromJson(
        jsonDecode(stageResponse.body) as Map<String, Object?>,
      );

      final browseResponse = await client.post(
        baseUri.resolve('/rpc/v1/sessions/browse'),
        headers: authJsonHeaders(),
        body: jsonEncode(<String, Object?>{
          'stagedId': staged.stagedId,
          'sort': 'newest',
          'page': 2,
        }),
      );
      expect(browseResponse.statusCode, equals(200));
      final browseJson =
          jsonDecode(browseResponse.body) as Map<String, Object?>;
      expect(
        (browseJson['items'] as List<Object?>).single,
        containsPair('title', 'Browse newest p2'),
      );

      final browseWithQueryAndLimitResponse = await client.post(
        baseUri.resolve('/rpc/v1/sessions/browse'),
        headers: authJsonHeaders(),
        body: jsonEncode(<String, Object?>{
          'stagedId': staged.stagedId,
          'sort': 'newest',
          'page': 1,
          'query': 'ambient',
          'limit': 12,
        }),
      );
      expect(browseWithQueryAndLimitResponse.statusCode, equals(200));
      final browseQueryLimitJson = jsonDecode(
        browseWithQueryAndLimitResponse.body,
      ) as Map<String, Object?>;
      expect(
        (browseQueryLimitJson['items'] as List<Object?>).single,
        containsPair('title', 'Browse newest p1 q=ambient l=12'),
      );

      final badLimitResponse = await client.post(
        baseUri.resolve('/rpc/v1/sessions/browse'),
        headers: authJsonHeaders(),
        body: jsonEncode(<String, Object?>{
          'stagedId': staged.stagedId,
          'limit': 0,
        }),
      );
      expect(badLimitResponse.statusCode, equals(400));

      final searchResponse = await client.post(
        baseUri.resolve('/rpc/v1/sessions/search'),
        headers: authJsonHeaders(),
        body: jsonEncode(<String, Object?>{
          'stagedId': staged.stagedId,
          'query': 'forest',
        }),
      );
      expect(searchResponse.statusCode, equals(200));
      final searchJson =
          jsonDecode(searchResponse.body) as Map<String, Object?>;
      expect(
        (searchJson['items'] as List<Object?>).single,
        containsPair('title', 'Search forest'),
      );

      final itemResponse = await client.post(
        baseUri.resolve('/rpc/v1/sessions/item'),
        headers: authJsonHeaders(),
        body: jsonEncode(<String, Object?>{
          'stagedId': staged.stagedId,
          'externalId': 'W42',
        }),
      );
      expect(itemResponse.statusCode, equals(200));
      final detail = FulfillmentCatalogDetail.fromJson(
        jsonDecode(itemResponse.body) as Map<String, Object?>,
      );
      expect(detail.title, equals('Work W42'));

      final planResponse = await client.post(
        baseUri.resolve('/rpc/v1/sessions/download_plan'),
        headers: authJsonHeaders(),
        body: jsonEncode(<String, Object?>{
          'stagedId': staged.stagedId,
          'externalId': 'W42',
        }),
      );
      expect(planResponse.statusCode, equals(200));
      final plan = DownloadPlan.fromJson(
        jsonDecode(planResponse.body) as Map<String, Object?>,
      );
      expect(plan, isA<ArchiveDownloadPlan>());

      final pngResponse = await client.post(
        baseUri.resolve('/rpc/v1/media/fetch'),
        headers: authJsonHeaders(),
        body: jsonEncode(
          const RunnerFetchMediaRequest(
            url: 'https://img.cdn.example.com/cover.png',
            allowedHosts: <String>['*.cdn.example.com'],
            maxBytes: 1024,
            requireRasterImage: true,
          ).toJson(),
        ),
      );
      expect(pngResponse.statusCode, equals(200));
      final media = RunnerFetchMediaResponse.fromJson(
        jsonDecode(pngResponse.body) as Map<String, Object?>,
      );
      expect(media.contentType, equals('image/png'));

      final svgResponse = await client.post(
        baseUri.resolve('/rpc/v1/media/fetch'),
        headers: authJsonHeaders(),
        body: jsonEncode(
          const RunnerFetchMediaRequest(
            url: 'https://img.cdn.example.com/evil.svg',
            allowedHosts: <String>['*.cdn.example.com'],
            maxBytes: 1024,
            requireRasterImage: true,
          ).toJson(),
        ),
      );
      expect(svgResponse.statusCode, equals(415));

      final nonJsonResponse = await client.post(
        baseUri.resolve('/rpc/v1/sessions/search'),
        headers: const <String, String>{
          'x-runner-token': runnerToken,
          'content-type': 'text/plain',
        },
        body: 'hello',
      );
      expect(nonJsonResponse.statusCode, equals(415));

      final badUtf8Response = await client.post(
        baseUri.resolve('/rpc/v1/sessions/search'),
        headers: authJsonHeaders(),
        body: <int>[0xFF, 0xFE, 0xFD],
      );
      expect(badUtf8Response.statusCode, equals(400));

      final deleteResponse = await client.delete(
        baseUri.resolve('/rpc/v1/artifacts/${staged.stagedId}'),
        headers: const <String, String>{'x-runner-token': runnerToken},
      );
      expect(deleteResponse.statusCode, equals(200));

      final afterDeleteResponse = await client.post(
        baseUri.resolve('/rpc/v1/sessions/browse'),
        headers: authJsonHeaders(),
        body: jsonEncode(<String, Object?>{'stagedId': staged.stagedId}),
      );
      expect(afterDeleteResponse.statusCode, equals(404));
    },
  );

  test('clears extension cookies even when delete finds no staged artifact', () async {
    final pxBytes = buildPxZip(
      manifest: sampleManifest(),
      script: r'''
async function getWorkDetail(id) {
  const res = await phonarrHost.fetch({ url: 'https://audio.example.com/item' });
  return {
    providerId: 'example.audio',
    externalId: id,
    title: res.body,
    contentRating: 'safe',
  };
}
''',
    );
    final cookieExecutor = OutboundHttpExecutor(
      directClient: MockClient((http.Request request) async {
        return http.Response(
          request.headers['cookie'] ?? 'none',
          200,
          headers: const <String, String>{
            'set-cookie': 'session=persist-1; Path=/',
          },
        );
      }),
    );
    addTearDown(cookieExecutor.close);
    final store = ArtifactStageStore(stageDirectory: tempDirectory);
    final runtime = PxExtensionRuntime(httpExecutor: cookieExecutor);
    final cookieServer = RunnerRpcServer(
      runnerToken: runnerToken,
      stageStore: store,
      extensionRuntime: runtime,
      mediaFetcher: RunnerMediaFetcher(httpExecutor: cookieExecutor),
    );
    final httpServer = await cookieServer.start(bindHost: '127.0.0.1', port: 0);
    final localBase = Uri.parse('http://127.0.0.1:${httpServer.port}');
    addTearDown(() => cookieServer.close(force: true));

    final staged = await store.stage(
      StageArtifactRequest(
        ecosystem: 'phonarr',
        artifactId: 'cookie.ext',
        expectedSha256: sha256.convert(pxBytes).toString(),
        base64Bytes: base64Encode(pxBytes),
      ),
    );
    final pkg = await store.loadPackage(staged.stagedId);
    await runtime.getWorkDetail(
      extensionKey: staged.stagedId,
      package: pkg,
      externalId: 'w1',
    );
    // Remove artifact file directly so delete throws 404 NotFoundError.
    await File('${tempDirectory.path}/${staged.stagedId}.px').delete();
    final deleteRes = await client.delete(
      localBase.resolve('/rpc/v1/artifacts/${staged.stagedId}'),
      headers: const <String, String>{'x-runner-token': runnerToken},
    );
    expect(deleteRes.statusCode, equals(404));

    // Re-stage the same artifact and verify cookie jar was cleared by finally.
    await store.stage(
      StageArtifactRequest(
        ecosystem: 'phonarr',
        artifactId: 'cookie.ext',
        expectedSha256: sha256.convert(pxBytes).toString(),
        base64Bytes: base64Encode(pxBytes),
      ),
    );
    final afterDelete = await runtime.getWorkDetail(
      extensionKey: staged.stagedId,
      package: await store.loadPackage(staged.stagedId),
      externalId: 'w1',
    );
    expect(afterDelete.title, equals('none'));
  });

  test(
    'normalizes padded stagedId so DELETE clears session cookie jar',
    () async {
      final pxBytes = buildPxZip(
        manifest: sampleManifest(),
        script: r'''
async function getWorkDetail(id) {
  const res = await phonarrHost.fetch({ url: 'https://audio.example.com/item' });
  return {
    providerId: 'example.audio',
    externalId: id,
    title: res.body,
    contentRating: 'safe',
  };
}
''',
      );
      final cookieExecutor = OutboundHttpExecutor(
        directClient: MockClient((http.Request request) async {
          return http.Response(
            request.headers['cookie'] ?? 'none',
            200,
            headers: const <String, String>{
              'set-cookie': 'session=padded-1; Path=/',
            },
          );
        }),
      );
      addTearDown(cookieExecutor.close);
      final store = ArtifactStageStore(stageDirectory: tempDirectory);
      final runtime = PxExtensionRuntime(httpExecutor: cookieExecutor);
      final cookieServer = RunnerRpcServer(
        runnerToken: runnerToken,
        stageStore: store,
        extensionRuntime: runtime,
        mediaFetcher: RunnerMediaFetcher(httpExecutor: cookieExecutor),
      );
      final httpServer = await cookieServer.start(
        bindHost: '127.0.0.1',
        port: 0,
      );
      final localBase = Uri.parse('http://127.0.0.1:${httpServer.port}');
      addTearDown(() => cookieServer.close(force: true));

      final digest = sha256.convert(pxBytes).toString();
      final staged = await store.stage(
        StageArtifactRequest(
          ecosystem: 'phonarr',
          artifactId: 'padded.cookie',
          expectedSha256: digest,
          base64Bytes: base64Encode(pxBytes),
        ),
      );

      final firstItem = await client.post(
        localBase.resolve('/rpc/v1/sessions/item'),
        headers: authJsonHeaders(),
        body: jsonEncode(<String, Object?>{
          'stagedId': '  ${staged.stagedId}  ',
          'externalId': 'w1',
        }),
      );
      expect(firstItem.statusCode, equals(200));
      expect(
        (jsonDecode(firstItem.body) as Map<String, Object?>)['title'],
        equals('none'),
      );

      // Second request with normalized stagedId sees cookie from padded call.
      final secondItem = await client.post(
        localBase.resolve('/rpc/v1/sessions/item'),
        headers: authJsonHeaders(),
        body: jsonEncode(<String, Object?>{
          'stagedId': staged.stagedId,
          'externalId': 'w2',
        }),
      );
      expect(secondItem.statusCode, equals(200));
      expect(
        (jsonDecode(secondItem.body) as Map<String, Object?>)['title'],
        equals('session=padded-1'),
      );

      final deleteRes = await client.delete(
        localBase.resolve('/rpc/v1/artifacts/${staged.stagedId}'),
        headers: const <String, String>{'x-runner-token': runnerToken},
      );
      expect(deleteRes.statusCode, equals(200));

      await store.stage(
        StageArtifactRequest(
          ecosystem: 'phonarr',
          artifactId: 'padded.cookie',
          expectedSha256: digest,
          base64Bytes: base64Encode(pxBytes),
        ),
      );
      final afterDelete = await client.post(
        localBase.resolve('/rpc/v1/sessions/item'),
        headers: authJsonHeaders(),
        body: jsonEncode(<String, Object?>{
          'stagedId': staged.stagedId,
          'externalId': 'w3',
        }),
      );
      expect(afterDelete.statusCode, equals(200));
      expect(
        (jsonDecode(afterDelete.body) as Map<String, Object?>)['title'],
        equals('none'),
      );
    },
  );

  test(
    'bin/phonarr_runner.dart exits non-zero when RUNNER_TOKEN is unset',
    () async {
      final result = await Process.run(
        Platform.resolvedExecutable,
        <String>['run', 'bin/phonarr_runner.dart'],
        environment: <String, String>{'RUNNER_TOKEN': ''},
        includeParentEnvironment: true,
      );
      expect(result.exitCode, isNot(0));
      expect('${result.stderr}', contains('RUNNER_TOKEN'));
    },
  );
}
