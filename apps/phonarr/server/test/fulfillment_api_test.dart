import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as path;
import 'package:phonarr_core/phonarr_core.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

final List<int> _jpegBytes = <int>[
  0xFF,
  0xD8,
  0xFF,
  0xE0,
  0x00,
  0x10,
  0x4A,
  0x46,
];

Future<void> main() async {
  final providersDir = await Directory.systemTemp.createTemp(
    'phonarr_test_providers_',
  );
  final packResult = await Process.run(Platform.resolvedExecutable, [
    'run',
    'uniseerr_foundation:copy_providers',
    providersDir.path,
    'phonarr',
  ]);
  if (packResult.exitCode != 0) {
    throw StateError(
      'copy_providers failed: ${packResult.stdout}\n${packResult.stderr}',
    );
  }
  ProviderExtension.setDirectoryOverride(providersDir);
  tearDownAll(() async {
    ProviderExtension.setDirectoryOverride(null);
    if (await providersDir.exists()) {
      await providersDir.delete(recursive: true);
    }
  });
  final store = (await ProviderExtension.stores()).entries.single;
  final coverHost = (store.value['covers']! as List).first as String;

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('phonarr_api_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  if (store.value['accountUnavailable'] != null) {
    test(
      'catalog-only bundle refuses account writes and purchased jobs',
      () async {
        final app = PhonarrApp.create(
          config: PhonarrConfig(
            configDir: tempDir.path,
            dataDir: tempDir.path,
            apiKey: 'fixture-api-key',
          ),
          database: PhonarrDatabase.inMemory(),
        );
        addTearDown(app.close);
        Future<int> send(String method, String path, [Object? input]) async {
          final response = await app.handler(
            shelf.Request(
              method,
              Uri.parse('http://localhost/api/v1/$path'),
              headers: {
                'x-api-key': 'fixture-api-key',
                'content-type': 'application/json',
              },
              body: input == null ? null : jsonEncode(input),
            ),
          );
          expect(await response.readAsString(), isNot(contains('test-cookie')));
          return response.statusCode;
        }

        final base = 'users/1/providers/${store.key}';
        expect(
          await send('PUT', '$base/session', {'cookies': 'sid=test-cookie'}),
          503,
        );
        expect(await send('GET', '$base/purchases'), 503);
        expect(
          await send('POST', 'requests', {
            'providerId': store.key,
            'externalId': 'fixture',
            'title': 'Example',
            'requestedBy': 'fixture',
            'requestedByUserId': 1,
          }),
          503,
        );
        expect(await send('DELETE', '$base/session'), 200);
      },
    );
  }

  test('Fulfillment v1 routes, KeigoSub contract, Retail session, and OpenAPI parity', () async {
    final keigoCalls = <String>[];
    final prowlarrQueries = <Uri>[];
    final asmrDir = Directory(path.join(tempDir.path, 'data', 'media', 'asmr'));
    final doujinshiDir = Directory(
      path.join(tempDir.path, 'data', 'doujinshi'),
    );
    final workDir = Directory(
      path.join(asmrDir.path, '[RJ01234567] Test Work'),
    );
    await Directory(path.join(workDir.path, '_extras')).create(recursive: true);
    await File(path.join(workDir.path, '01_track.flac'))
        .writeAsBytes(<int>[1, 2]);
    await File(path.join(workDir.path, '_extras', 'art.jpg'))
        .writeAsBytes(_jpegBytes);

    final db = PhonarrDatabase.inMemory();
    db.works.upsert(
      AsmrWorkRecord(
        externalId: 'RJ01234567',
        providerId: 'retail',
        workCode: 'RJ01234567',
        title: 'Test Work',
        circle: 'Test Circle',
        voiceActors: const <String>['Alice'],
        tags: const <String>['whisper'],
        isAdult: true,
        relativePath: '[RJ01234567] Test Work',
        trackCount: 1,
        hasScripts: false,
        hasExtras: true,
        extrasCount: 1,
        updatedAt: DateTime.now().toUtc().toIso8601String(),
      ),
    );

    final openApiPath = path.normalize(
      path.join(
        Directory.current.path,
        '..',
        '..',
        'docs',
        'api',
        'openapi.yaml',
      ),
    );
    final openApiYaml = await File(openApiPath).readAsString();

    final config = PhonarrConfig(
      configDir: path.join(tempDir.path, 'config'),
      dataDir: path.join(tempDir.path, 'data'),
      asmrDir: asmrDir.path,
      doujinshiDir: doujinshiDir.path,
      apiKey: 'phonarr-api-key-test',
      prowlarrUrl: 'http://prowlarr.local:9696',
      prowlarrApiKey: 'prowlarr-key',
      keigosubUrl: 'http://keigosub.local:8080',
      keigosubApiKey: 'keigosub-key',
    );

    final app = PhonarrApp.create(
      config: config,
      database: db,
      openApiSpecPath: openApiPath,
      prowlarrHttpClient: MockClient((http.Request request) async {
        prowlarrQueries.add(request.url);
        return http.Response(
          jsonEncode(<Map<String, Object?>>[
            <String, Object?>{
              'guid': 'nzb-1',
              'indexerId': 2,
              'indexer': 'AudioIndexer',
              'title': '[RJ01234567] FLAC',
              'size': 500000000,
              'protocol': 'usenet',
            },
          ]),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      }),
      keigoSubHttpClient: MockClient((http.Request request) async {
        keigoCalls.add('${request.method} ${request.url.path}');
        expect(request.headers['x-api-key'], 'keigosub-key');
        expect(request.headers['authorization'], 'Bearer keigosub-key');
        if (request.url.path == '/api/v1/jobs') {
          return http.Response(
            jsonEncode(const <String, Object?>{
              'job_id': 'sub-42',
              'status': 'queued',
            }),
            202,
          );
        }
        if (request.url.path == '/api/v1/status') {
          expect(request.url.queryParameters['external_id'], 'RJ01234567');
          return http.Response(
            jsonEncode(const <String, Object?>{'status': 'completed'}),
            200,
          );
        }
        if (request.url.path == '/api/v1/render-lrc') {
          return http.Response(
            jsonEncode(const <String, Object?>{'ok': true}),
            200,
          );
        }
        return http.Response('not found', 404);
      }),
      coverHttpClient: MockClient((http.Request request) async {
        return http.Response.bytes(_jpegBytes, 200);
      }),
    );
    addTearDown(app.close);

    const authHeaders = <String, String>{'x-api-key': 'phonarr-api-key-test'};

    // OpenAPI route & tag coverage gate.
    final report = verifyOpenApiRouteCoverage(
      openApiYamlOrJson: openApiYaml,
      registeredRoutes: app.registeredRoutes,
    );
    expect(
      report.isValid,
      isTrue,
      reason:
          'missingInSpec=${report.missingInSpec}, '
          'extraInSpec=${report.extraInSpec}, '
          'untagged=${report.untaggedOperations}',
    );

    // Healthz is public; /api-docs and /api/v1/* require authentication.
    expect(
      (await app.handler(
        shelf.Request('GET', Uri.parse('http://localhost:8090/healthz')),
      )).statusCode,
      200,
    );
    expect(
      (await app.handler(
        shelf.Request('GET', Uri.parse('http://localhost:8090/api-docs')),
      )).statusCode,
      401,
    );
    final docsResponse = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8090/api-docs'),
        headers: authHeaders,
      ),
    );
    expect(docsResponse.statusCode, 200);
    final docsHtml = await docsResponse.readAsString();
    expect(docsHtml, isNot(contains('https://')));
    expect(
      docsResponse.headers['content-security-policy'],
      contains("script-src 'self'"),
    );

    final initResponse = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8090/api-docs/swagger-init.js'),
        headers: authHeaders,
      ),
    );
    final initScript = await initResponse.readAsString();
    expect(initScript, contains('validatorUrl: null'));
    expect(initScript, contains('persistAuthorization: false'));

    // System status
    final statusResponse = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8090/api/v1/system/status'),
        headers: authHeaders,
      ),
    );
    expect(statusResponse.statusCode, 200);
    final statusJson =
        jsonDecode(await statusResponse.readAsString()) as Map<String, Object?>;
    expect(statusJson['mediaType'], 'asmr');
    expect(
      statusJson['capabilities'],
      containsAll(<String>['subtitles', 'lrc_modes', 'releases']),
    );

    // Cover endpoint rejects raw URLs and serves opaque cached tokens.
    final badCover = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8090/api/v1/catalog/cover/https%3A%2F%2Fevil.example%2Fa.jpg',
        ),
        headers: authHeaders,
      ),
    );
    expect(badCover.statusCode, 400);

    final coverToken = app.coverCacheService.registerCover(
      providerId: 'retail',
      url: 'https://$coverHost/sample.jpg',
      useRunner: false,
    );
    final okCover = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8090/api/v1/catalog/cover/$coverToken'),
        headers: authHeaders,
      ),
    );
    expect(okCover.statusCode, 200);
    expect(okCover.headers['content-type'], 'image/jpeg');
    expect(
      okCover.headers['content-security-policy'],
      "default-src 'none'; sandbox",
    );

    // M1: _extras route preserves strict sandboxed CSP through app.handler.
    final extraResponse = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8090/api/v1/library/RJ01234567/extras/art.jpg',
        ),
        headers: authHeaders,
      ),
    );
    expect(extraResponse.statusCode, 200);
    expect(extraResponse.headers['content-type'], 'image/jpeg');
    expect(
      extraResponse.headers['content-security-policy'],
      "default-src 'none'; sandbox",
    );

    // Releases search sends Newznab audio categories.
    final releasesResponse = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8090/api/v1/releases/search?query=RJ01234567',
        ),
        headers: authHeaders,
      ),
    );
    expect(releasesResponse.statusCode, 200);
    expect(prowlarrQueries.single.queryParametersAll['categories'], <String>[
      '3000',
      '3030',
      '3040',
    ]);

    // Requests create (202), poll (?ids=...), and cancel (DELETE).
    final createResponse = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8090/api/v1/requests'),
        headers: <String, String>{
          ...authHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{
          'providerId': 'local',
          'externalId': 'RJ01234567',
          'title': 'Test Work',
          'requestedBy': 'uniseerr',
        }),
      ),
    );
    expect(createResponse.statusCode, 202);
    final created =
        jsonDecode(await createResponse.readAsString()) as Map<String, Object?>;
    final requestId = created['remoteRequestId'] as String;

    final pollResponse = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8090/api/v1/requests?ids=$requestId'),
        headers: authHeaders,
      ),
    );
    expect(pollResponse.statusCode, 200);
    final polledItems =
        (jsonDecode(await pollResponse.readAsString())
                as Map<String, Object?>)['items']
            as List<Object?>;
    expect(polledItems, hasLength(1));

    final cancelResponse = await app.handler(
      shelf.Request(
        'DELETE',
        Uri.parse('http://localhost:8090/api/v1/requests/$requestId'),
        headers: authHeaders,
      ),
    );
    expect(cancelResponse.statusCode, 200);
    expect(
      (jsonDecode(await cancelResponse.readAsString())
          as Map<String, Object?>)['status'],
      'cancelled',
    );

    // L1: cancelling an already-cancelled request is idempotent (200).
    final repeatCancelResponse = await app.handler(
      shelf.Request(
        'DELETE',
        Uri.parse('http://localhost:8090/api/v1/requests/$requestId'),
        headers: authHeaders,
      ),
    );
    expect(repeatCancelResponse.statusCode, 200);
    expect(
      (jsonDecode(await repeatCancelResponse.readAsString())
          as Map<String, Object?>)['status'],
      'cancelled',
    );

    // L1: cancelling completed or failed requests returns 409 Conflict.
    final now = DateTime.now().toUtc().toIso8601String();
    for (final status in const <String>['completed', 'failed']) {
      final terminalId = 'req_$status';
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: terminalId,
          providerId: 'retail',
          externalId: 'RJ01234567',
          title: 'Terminal $status',
          requestedBy: 'uniseerr',
          status: status,
          progressPercent: status == 'completed' ? 100 : 0,
          stage: status,
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final terminalCancel = await app.handler(
        shelf.Request(
          'DELETE',
          Uri.parse('http://localhost:8090/api/v1/requests/$terminalId'),
          headers: authHeaders,
        ),
      );
      expect(terminalCancel.statusCode, 409);
      expect(db.requests.findById(terminalId)!.status, status);
    }

    // Library item fetches live KeigoSub status.
    final libraryItem = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8090/api/v1/library/RJ01234567'),
        headers: authHeaders,
      ),
    );
    expect(libraryItem.statusCode, 200);
    final libraryJson =
        jsonDecode(await libraryItem.readAsString()) as Map<String, Object?>;
    expect(
      (libraryJson['capabilitiesState']
          as Map<String, Object?>)['subtitlesStatus'],
      'completed',
    );

    // Named actions: generate_subtitles, set_lrc_mode, export_extras_cbz.
    final genSubs = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8090/api/v1/library/RJ01234567/actions/generate_subtitles',
        ),
        headers: <String, String>{
          ...authHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{'lrcMode': 'bilingual'}),
      ),
    );
    expect(genSubs.statusCode, 200);

    final setLrc = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8090/api/v1/library/RJ01234567/actions/set_lrc_mode',
        ),
        headers: <String, String>{
          ...authHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{'lrcMode': 'en-only'}),
      ),
    );
    expect(setLrc.statusCode, 200);

    expect(
      keigoCalls,
      containsAll(<String>[
        'GET /api/v1/status',
        'POST /api/v1/jobs',
        'POST /api/v1/render-lrc',
      ]),
    );

    // Per-user Retail receiver session endpoints (verified-v1 / originals-v1).
    final getInitialSession = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8090/api/v1/users/7/providers/${store.key}/session',
        ),
        headers: authHeaders,
      ),
    );
    expect(getInitialSession.statusCode, 200);
    final initialStatus = jsonDecode(
      await getInitialSession.readAsString(),
    ) as Map<String, Object?>;
    expect(initialStatus['sessionProtocol'], 'verified-v1');
    expect(initialStatus['downloadProtocol'], 'originals-v1');
    expect(initialStatus['downloads'], isFalse);
    expect(initialStatus['revision'], matches(RegExp(r'^[A-Za-z0-9_-]{32}$')));

    final rawPutSession = await app.handler(
      shelf.Request(
        'PUT',
        Uri.parse(
          'http://localhost:8090/api/v1/users/7/providers/${store.key}/session',
        ),
        headers: <String, String>{
          ...authHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{
          'cookies': '__Retail_SID=abc123; adultchecked=1',
        }),
      ),
    );
    expect(rawPutSession.statusCode, 400);

    final stalePutSession = await app.handler(
      shelf.Request(
        'PUT',
        Uri.parse(
          'http://localhost:8090/api/v1/users/7/providers/${store.key}/session',
        ),
        headers: <String, String>{
          ...authHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{
          'sessionProtocol': 'verified-v1',
          'revision': 'stale-revision',
          'cookies': <Object?>[],
        }),
      ),
    );
    expect(stalePutSession.statusCode, 409);

    final unauthorizedRequest = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8090/api/v1/requests'),
        headers: <String, String>{
          ...authHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{
          'providerId': store.key,
          'externalId': 'RJ01234567',
          'title': 'Unauthorized Original',
          'requestedBy': 'tester',
          'requestedByUserId': 7,
        }),
      ),
    );
    expect(unauthorizedRequest.statusCode, 403);

    final deleteSession = await app.handler(
      shelf.Request(
        'DELETE',
        Uri.parse(
          'http://localhost:8090/api/v1/users/7/providers/${store.key}/session',
        ),
        headers: authHeaders,
      ),
    );
    expect(deleteSession.statusCode, 200);
    expect(
      (jsonDecode(await deleteSession.readAsString())
          as Map<String, Object?>)['configured'],
      isFalse,
    );
  });

  test(
    'sanitizes extension catalog URLs and wires defaultLrcMode (M7/L3)',
    () async {
      final db = PhonarrDatabase.inMemory();
      final capturedLrcModes = <String?>[];
      final extSha = 'a' * 64;
      final extDir = Directory(path.join(tempDir.path, 'config', 'extensions'));
      await extDir.create(recursive: true);
      final extFile = File(path.join(extDir.path, 'audio-ext.px'));
      await extFile.writeAsBytes(<int>[1, 2, 3]);

      db.extensions.upsertDiscoveredExtension(
        id: 'audio-ext',
        repoId: 'repo-1',
        name: 'Audio Ext',
        version: '1.0.0',
        downloadUrl: 'https://repo.example.com/audio-ext.px',
        sha256: extSha,
        allowedHosts: const <String>['audio.example.com'],
        jpProxyPolicy: JpProxyPolicy.never,
        contentRating: 'safe',
        capabilities: const <String>['browse'],
      );
      db.extensions.setArtifactPath('audio-ext', extFile.path);
      db.extensions.approveExtension('audio-ext', extSha);
      // Compute actual digest for fake file so ensureApprovedAndStage succeeds.
      final realSha = sha256.convert(<int>[1, 2, 3]).toString();
      db.extensions.upsertDiscoveredExtension(
        id: 'audio-ext',
        repoId: 'repo-1',
        name: 'Audio Ext',
        version: '1.0.0',
        downloadUrl: 'https://repo.example.com/audio-ext.px',
        sha256: realSha,
        allowedHosts: const <String>['audio.example.com'],
        jpProxyPolicy: JpProxyPolicy.never,
        contentRating: 'safe',
        capabilities: const <String>['browse'],
      );
      db.extensions.setArtifactPath('audio-ext', extFile.path);
      db.extensions.approveExtension('audio-ext', realSha);

      db.works.upsert(
        AsmrWorkRecord(
          externalId: 'RJ09999999',
          providerId: 'retail',
          workCode: 'RJ09999999',
          title: 'LRC Work',
          voiceActors: const <String>[],
          tags: const <String>[],
          isAdult: false,
          relativePath: 'work-lrc',
          trackCount: 1,
          hasScripts: false,
          hasExtras: false,
          extrasCount: 0,
          updatedAt: DateTime.now().toUtc().toIso8601String(),
        ),
      );
      db.settings.setMany(const <String, String>{'defaultLrcMode': 'en-only'});

      final app = PhonarrApp.create(
        config: PhonarrConfig(
          configDir: path.join(tempDir.path, 'config'),
          dataDir: path.join(tempDir.path, 'data'),
          asmrDir: path.join(tempDir.path, 'data', 'media', 'asmr'),
          doujinshiDir: path.join(tempDir.path, 'data', 'doujinshi'),
          apiKey: 'phonarr-api-key-test',
          runnerUrl: 'http://runner.internal:8091',
          runnerToken: 'runner-token',
          keigosubUrl: 'http://keigosub.local:8080',
          keigosubApiKey: 'ks-key',
        ),
        database: db,
        runnerHttpClient: MockClient((http.Request request) async {
          if (request.url.path == '/rpc/v1/artifacts/stage') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'stagedId': 'st-1',
                'sha256': realSha,
                'sizeBytes': 3,
              }),
              200,
            );
          }
          if (request.url.path == '/rpc/v1/sessions/item') {
            return http.Response(
              jsonEncode(const <String, Object?>{
                'providerId': 'audio-ext',
                'externalId': 'item-1',
                'canonicalUrl': 'javascript:alert(1)',
                'title': 'Unsafe Detail',
                'creators': <String>[],
                'tags': <String>[],
                'contentRating': 'safe',
                'coverRef': null,
                'previewRefs': <String>[
                  'https://audio.example.com/ok.jpg',
                  'https://evil.example.com/bad.jpg',
                  'data:text/html,<script>',
                ],
                'audioPreviewRef': 'https://evil.example.com/sample.mp3',
                'metrics': <String, Object?>{},
              }),
              200,
            );
          }
          return http.Response('not found', 404);
        }),
        keigoSubHttpClient: MockClient((http.Request request) async {
          if (request.url.path == '/api/v1/jobs') {
            final body = jsonDecode(request.body) as Map<String, Object?>;
            capturedLrcModes.add(body['lrc_mode'] as String?);
            return http.Response(
              jsonEncode(const <String, Object?>{'status': 'queued'}),
              202,
            );
          }
          return http.Response('not found', 404);
        }),
      );
      addTearDown(app.close);

      final detailResponse = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8090/api/v1/catalog/audio-ext/item-1'),
          headers: const <String, String>{'x-api-key': 'phonarr-api-key-test'},
        ),
      );
      expect(detailResponse.statusCode, 200);
      final detailJson = jsonDecode(
        await detailResponse.readAsString(),
      ) as Map<String, Object?>;
      expect(detailJson['canonicalUrl'], isNull);
      expect(detailJson['audioPreviewRef'], isNull);
      final previews = detailJson['previewRefs'] as List<Object?>;
      expect(previews, hasLength(1));
      expect(previews.single as String, matches(RegExp(r'^[0-9a-f]{64}$')));

      final genSubs = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse(
            'http://localhost:8090/api/v1/library/RJ09999999/actions/generate_subtitles',
          ),
          headers: const <String, String>{
            'x-api-key': 'phonarr-api-key-test',
            'content-type': 'application/json',
          },
          body: '{}',
        ),
      );
      expect(genSubs.statusCode, 200);
      expect(capturedLrcModes, <String?>['en-only']);
    },
  );

  test('sanitizes reserved/single-label canonicalUrl and re-stages on runner 404 (H2/M1)', () async {
    final db = PhonarrDatabase.inMemory();
    final extDir = Directory(path.join(tempDir.path, 'config', 'extensions'));
    await extDir.create(recursive: true);
    final extFile = File(path.join(extDir.path, 'audio-ext.px'));
    await extFile.writeAsBytes(<int>[1, 2, 3]);
    final realSha = sha256.convert(<int>[1, 2, 3]).toString();

    db.extensions.upsertDiscoveredExtension(
      id: 'audio-ext',
      repoId: 'repo-1',
      name: 'Audio Ext',
      version: '1.0.0',
      downloadUrl: 'https://repo.example.com/audio-ext.px',
      sha256: realSha,
      allowedHosts: const <String>['audio.example.com'],
      jpProxyPolicy: JpProxyPolicy.never,
      contentRating: 'safe',
      capabilities: const <String>['browse', 'search'],
    );
    db.extensions.setArtifactPath('audio-ext', extFile.path);
    db.extensions.approveExtension('audio-ext', realSha);

    var stageCount = 0;
    var returnedCanonicalUrl = 'https://router.local/work/1';
    final app = PhonarrApp.create(
      config: PhonarrConfig(
        configDir: path.join(tempDir.path, 'config'),
        dataDir: path.join(tempDir.path, 'data'),
        asmrDir: path.join(tempDir.path, 'data', 'media', 'asmr'),
        doujinshiDir: path.join(tempDir.path, 'data', 'doujinshi'),
        apiKey: 'phonarr-api-key-test',
        runnerUrl: 'http://runner.internal:8091',
        runnerToken: 'runner-token',
      ),
      database: db,
      runnerHttpClient: MockClient((http.Request request) async {
        if (request.url.path == '/rpc/v1/artifacts/stage') {
          stageCount += 1;
          return http.Response(
            jsonEncode(<String, Object?>{
              'stagedId': 'st-$stageCount',
              'sha256': realSha,
              'sizeBytes': 3,
            }),
            200,
          );
        }
        if (request.url.path == '/rpc/v1/sessions/browse' ||
            request.url.path == '/rpc/v1/sessions/search') {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          if (body['stagedId'] == 'st-1') {
            return http.Response('{"error":"not staged"}', 404);
          }
          return http.Response(
            jsonEncode(<String, Object?>{
              'items': <Map<String, Object?>>[
                <String, Object?>{
                  'providerId': 'audio-ext',
                  'externalId': 'item-1',
                  'canonicalUrl': 'https://prowlarr/item/1',
                  'title': 'Item',
                  'creators': <String>[],
                  'tags': <String>[],
                  'contentRating': 'safe',
                  'metrics': <String, Object?>{},
                },
              ],
            }),
            200,
          );
        }
        if (request.url.path == '/rpc/v1/sessions/item') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'providerId': 'audio-ext',
              'externalId': 'item-1',
              'canonicalUrl': returnedCanonicalUrl,
              'title': 'Item',
              'creators': <String>[],
              'tags': <String>[],
              'contentRating': 'safe',
              'previewRefs': <String>[],
              'metrics': <String, Object?>{},
            }),
            200,
          );
        }
        return http.Response('not found', 404);
      }),
    );
    addTearDown(app.close);

    final browsed = await app.fulfillmentService.browseCatalog(
      providerId: 'audio-ext',
    );
    expect(stageCount, 2);
    expect(browsed.single.canonicalUrl, isNull);

    for (final badUrl in const <String>[
      'https://localhost/item',
      'https://prowlarr/item',
      'https://router.local/item',
      'https://svc.internal/item',
      'https://gw.home.arpa/item',
      'https://127.0.0.1/item',
    ]) {
      returnedCanonicalUrl = badUrl;
      final detail = await app.fulfillmentService.getCatalogItem(
        providerId: 'audio-ext',
        externalId: 'item-1',
      );
      expect(detail.canonicalUrl, isNull, reason: 'should reject $badUrl');
    }
  });
}
