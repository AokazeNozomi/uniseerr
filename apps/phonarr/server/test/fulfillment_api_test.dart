import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as path;
import 'package:phonarr/phonarr.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';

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
  const coverHost = 'covers.example.org';

  const fixedTimestamp = '2026-12-01T00:00:00.000Z';
  late Directory tempDir;

  setUp(() async {
    tempDir = await createPackageTestTempDir('phonarr_api_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test(
    'Fulfillment v1 routes, KeigoSub contract, and OpenAPI parity',
    () async {
      final keigoCalls = <String>[];
      final keigoLrcModes = <String?>[];
      final prowlarrQueries = <Uri>[];
      final asmrDir = Directory(
        path.join(tempDir.path, 'data', 'media', 'asmr'),
      );
      final doujinshiDir = Directory(
        path.join(tempDir.path, 'data', 'doujinshi'),
      );
      final workDir = Directory(
        path.join(asmrDir.path, '[RJ01234567] Test Work'),
      );
      await Directory(path.join(workDir.path, '_extras'))
          .create(recursive: true);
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
          updatedAt: fixedTimestamp,
        ),
      );

      final openApiPath = path.normalize(
        path.join(Directory.current.path, '..', 'docs', 'api', 'openapi.yaml'),
      );
      final openApiYaml = await File(openApiPath).readAsString();

      final config = PhonarrConfig(
        configDir: path.join(tempDir.path, 'config'),
        dataDir: path.join(tempDir.path, 'data'),
        asmrDir: asmrDir.path,
        doujinshiDir: doujinshiDir.path,
        apiKey: 'phonarr-api-key-test',
        runnerUrl: 'http://runner.internal:8091',
        runnerToken: 'runner-token',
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
            final body = jsonDecode(request.body) as Map<String, Object?>;
            keigoLrcModes.add(body['lrc_mode'] as String?);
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
        runnerHttpClient: MockClient((http.Request request) async {
          if (request.url.path == '/rpc/v1/media/fetch') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'contentType': 'image/jpeg',
                'sizeBytes': _jpegBytes.length,
                'base64Bytes': base64Encode(_jpegBytes),
              }),
              200,
            );
          }
          return http.Response('not found', 404);
        }),
      );
      addTearDown(app.close);

      final authHeaders = issueTestSessionHeaders(db);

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
      final statusJson = jsonDecode(
        await statusResponse.readAsString(),
      ) as Map<String, Object?>;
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
        providerId: 'audio-ext',
        url: 'https://$coverHost/sample.jpg',
        allowedHosts: const <String>[coverHost],
        useRunner: true,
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

      // _extras route preserves strict sandboxed CSP through app.handler.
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
      final created = jsonDecode(
        await createResponse.readAsString(),
      ) as Map<String, Object?>;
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

      // Cancelling an already-cancelled request is idempotent (200).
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

      // Cancelling completed or failed requests returns 409 Conflict.
      final now = fixedTimestamp;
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

      // Named actions: generate_subtitles (fresh-install default -> bilingual), set_lrc_mode.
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
          body: '{}',
        ),
      );
      expect(genSubs.statusCode, 200);
      expect(keigoLrcModes, <String?>['bilingual']);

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
    },
  );

  test('sanitizes extension catalog URLs and wires defaultLrcMode and bilingual fallback', () async {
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
        updatedAt: fixedTimestamp,
      ),
    );
    db.settings.setMany(const <String, String>{'otherSetting': 'value'});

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

    final sessionHeaders = issueTestSessionHeaders(db);
    final detailResponse = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8090/api/v1/catalog/audio-ext/item-1'),
        headers: sessionHeaders,
      ),
    );
    expect(detailResponse.statusCode, 200);
    final detailJson =
        jsonDecode(await detailResponse.readAsString()) as Map<String, Object?>;
    expect(detailJson['canonicalUrl'], isNull);
    expect(detailJson['audioPreviewRef'], isNull);
    final previews = detailJson['previewRefs'] as List<Object?>;
    expect(previews, hasLength(1));
    expect(previews.single as String, matches(RegExp(r'^[0-9a-f]{64}$')));

    // Fresh install (no defaultLrcMode saved) defaults to bilingual.
    final defaultGenSubs = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8090/api/v1/library/RJ09999999/actions/generate_subtitles',
        ),
        headers: <String, String>{
          ...sessionHeaders,
          'content-type': 'application/json',
        },
        body: '{}',
      ),
    );
    expect(defaultGenSubs.statusCode, 200);

    db.settings.setMany(const <String, String>{'defaultLrcMode': 'en-only'});
    final configuredGenSubs = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8090/api/v1/library/RJ09999999/actions/generate_subtitles',
        ),
        headers: <String, String>{
          ...sessionHeaders,
          'content-type': 'application/json',
        },
        body: '{}',
      ),
    );
    expect(configuredGenSubs.statusCode, 200);
    expect(capturedLrcModes, <String?>['bilingual', 'en-only']);
  });

  test('sanitizes reserved/single-label canonicalUrl, propagates hasMore, clamps pagination, and re-stages on runner 404', () async {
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
    final recordedCatalogRequests = <Map<String, Object?>>[];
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
          recordedCatalogRequests.add(body);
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
              'hasMore': true,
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

    final sessionHeaders = issueTestSessionHeaders(db);
    final browseResponse = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8090/api/v1/catalog/browse?providerId=audio-ext&page=0&limit=500',
        ),
        headers: sessionHeaders,
      ),
    );
    expect(browseResponse.statusCode, 200);
    final browseJson =
        jsonDecode(await browseResponse.readAsString()) as Map<String, Object?>;
    expect(stageCount, 2);
    expect(browseJson['hasMore'], isTrue);
    expect(recordedCatalogRequests.last['page'], 1);
    expect(recordedCatalogRequests.last['limit'], 100);
    expect(
      ((browseJson['items'] as List<Object?>).single
          as Map<String, Object?>)['canonicalUrl'],
      isNull,
    );

    final searchResponse = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8090/api/v1/catalog/search?providerId=audio-ext&query=rain&page=-3&limit=0',
        ),
        headers: sessionHeaders,
      ),
    );
    expect(searchResponse.statusCode, 200);
    final searchJson =
        jsonDecode(await searchResponse.readAsString()) as Map<String, Object?>;
    expect(searchJson['hasMore'], isTrue);
    expect(recordedCatalogRequests.last['page'], 1);
    expect(recordedCatalogRequests.last['limit'], 1);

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

  test(
    'returns 409 on ambiguous externalId and 400 on invalid settings values',
    () async {
      final db = PhonarrDatabase.inMemory();
      for (final provider in const <String>['provider-a', 'provider-b']) {
        db.works.upsert(
          AsmrWorkRecord(
            externalId: 'shared-id',
            providerId: provider,
            title: 'Work $provider',
            voiceActors: const <String>[],
            tags: const <String>[],
            isAdult: false,
            relativePath: 'work-$provider',
            trackCount: 1,
            hasScripts: false,
            hasExtras: false,
            extrasCount: 0,
            updatedAt: fixedTimestamp,
          ),
        );
      }

      final app = PhonarrApp.create(
        config: PhonarrConfig(
          configDir: path.join(tempDir.path, 'config'),
          dataDir: path.join(tempDir.path, 'data'),
          asmrDir: path.join(tempDir.path, 'data', 'media', 'asmr'),
          doujinshiDir: path.join(tempDir.path, 'data', 'doujinshi'),
          apiKey: 'phonarr-api-key-test',
        ),
        database: db,
      );
      addTearDown(app.close);

      final authHeaders = <String, String>{
        ...issueTestSessionHeaders(db),
        'content-type': 'application/json',
      };

      expect(
        () => db.works.findByExternalId('shared-id'),
        throwsA(isA<ConflictError>()),
      );
      final ambiguousResponse = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8090/api/v1/library/shared-id'),
          headers: authHeaders,
        ),
      );
      expect(ambiguousResponse.statusCode, 409);

      for (final badSettings in const <Map<String, Object?>>[
        <String, Object?>{'defaultLrcMode': 'jp-only'},
        <String, Object?>{'preferLossless': 'maybe'},
        <String, Object?>{'transcodeWavToFlac': 'invalid'},
      ]) {
        final response = await app.handler(
          shelf.Request(
            'PUT',
            Uri.parse('http://localhost:8090/api/v1/settings'),
            headers: authHeaders,
            body: jsonEncode(<String, Object?>{'settings': badSettings}),
          ),
        );
        expect(
          response.statusCode,
          400,
          reason: 'Expected 400 for invalid settings $badSettings',
        );
      }

      final validResponse = await app.handler(
        shelf.Request(
          'PUT',
          Uri.parse('http://localhost:8090/api/v1/settings'),
          headers: authHeaders,
          body: jsonEncode(const <String, Object?>{
            'settings': <String, Object?>{
              'defaultLrcMode': 'en',
              'preferLossless': 'true',
              'transcodeWavToFlac': '0',
            },
          }),
        ),
      );
      expect(validResponse.statusCode, 200);
      final saved =
          (jsonDecode(await validResponse.readAsString())
                  as Map<String, Object?>)['settings']
              as Map<String, Object?>;
      expect(saved['defaultLrcMode'], 'en-only');
      expect(saved['preferLossless'], 'true');
      expect(saved['transcodeWavToFlac'], 'false');
    },
  );

  test('migrates v1 SQLite database through v2 and v3 preserving rows and adding index', () async {
    final dbPath = path.join(tempDir.path, 'legacy_v1.db');
    final raw = sqlite.sqlite3.open(dbPath);
    try {
      final v1Manager = SqliteDatabaseManager.open(dbPath);
      try {
        v1Manager.migrate(<DatabaseMigration>[phonarrMigrations.first]);
      } finally {
        v1Manager.close();
      }
      raw.execute(
        'INSERT INTO asmr_works ('
        '  external_id, provider_id, rj_code, title, circle, '
        '  voice_actors_json, tags_json, is_adult, relative_path, '
        '  track_count, has_scripts, has_extras, extras_count, '
        '  jellyfin_item_id, updated_at'
        ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);',
        <Object?>[
          'legacy-1',
          'retail',
          'RJ00001111',
          'Legacy Work',
          'Legacy Circle',
          '["Actor A"]',
          '["calm"]',
          1,
          '[RJ00001111] Legacy Work',
          4,
          1,
          0,
          0,
          'jf-99',
          fixedTimestamp,
        ],
      );
    } finally {
      raw.dispose();
    }

    final migrated = PhonarrDatabase.open(dbPath);
    addTearDown(migrated.close);

    final preserved = migrated.works.findByKey('retail', 'legacy-1');
    expect(preserved, isNotNull);
    expect(preserved!.workCode, 'RJ00001111');
    expect(preserved.title, 'Legacy Work');
    expect(preserved.circle, 'Legacy Circle');
    expect(preserved.voiceActors, const <String>['Actor A']);
    expect(preserved.tags, const <String>['calm']);
    expect(preserved.isAdult, isTrue);
    expect(preserved.trackCount, 4);
    expect(preserved.hasScripts, isTrue);
    expect(preserved.jellyfinItemId, 'jf-99');
    expect(preserved.lrcMode, isNull);
    expect(preserved.subtitlesStatus, isNull);
    expect(preserved.subtitlesError, isNull);
    expect(preserved.audioFormat, isNull);

    final columns = migrated.manager.database
        .select('PRAGMA table_info(asmr_works);')
        .map((row) => row['name'] as String)
        .toSet();
    expect(
      columns,
      containsAll(<String>[
        'work_code',
        'lrc_mode',
        'subtitles_status',
        'subtitles_error',
        'audio_format',
      ]),
    );

    final indexes = migrated.manager.database
        .select(
          "SELECT name FROM sqlite_master WHERE type = 'index' "
          "AND tbl_name = 'asmr_works';",
        )
        .map((row) => row['name'] as String)
        .toSet();
    expect(indexes, contains('idx_asmr_works_relative_path'));

    // updateSubtitleState sets fields, upsert COALESCE preserves them.
    migrated.works.updateSubtitleState(
      providerId: 'retail',
      externalId: 'legacy-1',
      lrcMode: 'bilingual',
      subtitlesStatus: 'error',
      subtitlesError: 'Temporary failure',
      now: DateTime.utc(2026, 12, 2),
    );
    migrated.works.upsert(
      AsmrWorkRecord(
        externalId: 'legacy-1',
        providerId: 'retail',
        workCode: 'RJ00001111',
        title: 'Legacy Work',
        circle: 'Legacy Circle',
        voiceActors: const <String>['Actor A'],
        tags: const <String>['calm'],
        isAdult: true,
        relativePath: '[RJ00001111] Legacy Work',
        trackCount: 4,
        hasScripts: true,
        hasExtras: false,
        extrasCount: 0,
        audioFormat: 'FLAC',
        updatedAt: fixedTimestamp,
      ),
    );
    final afterScan = migrated.works.findByKey('retail', 'legacy-1')!;
    expect(afterScan.audioFormat, 'FLAC');
    expect(afterScan.lrcMode, 'bilingual');
    expect(afterScan.subtitlesStatus, 'error');
    expect(afterScan.subtitlesError, 'Temporary failure');

    migrated.works.updateSubtitleState(
      providerId: 'retail',
      externalId: 'legacy-1',
      subtitlesStatus: 'ready',
      clearSubtitlesError: true,
      now: DateTime.utc(2026, 12, 3),
    );
    final afterClear = migrated.works.findByKey('retail', 'legacy-1')!;
    expect(afterClear.subtitlesStatus, 'ready');
    expect(afterClear.subtitlesError, isNull);
  });

  test('migrates v3 SQLite database to v4 adding translate_requested defaulting to 0', () async {
    final dbPath = path.join(tempDir.path, 'legacy_v3.db');
    final raw = sqlite.sqlite3.open(dbPath);
    try {
      final v3Manager = SqliteDatabaseManager.open(dbPath);
      try {
        v3Manager.migrate(
          phonarrMigrations
              .where((migration) => migration.version <= 3)
              .toList(growable: false),
        );
      } finally {
        v3Manager.close();
      }
      raw.execute(
        'INSERT INTO fulfillment_requests ('
        '  remote_request_id, provider_id, external_id, title, requested_by, '
        '  status, progress_percent, stage, is_adult, created_at, updated_at'
        ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);',
        <Object?>[
          'legacy-req-1',
          'retail',
          'RJ00002222',
          'Legacy Request',
          'tester',
          'queued',
          0,
          'queued',
          0,
          fixedTimestamp,
          fixedTimestamp,
        ],
      );
    } finally {
      raw.dispose();
    }

    final migrated = PhonarrDatabase.open(dbPath);
    addTearDown(migrated.close);

    final columns = migrated.manager.database
        .select('PRAGMA table_info(fulfillment_requests);')
        .map((row) => row['name'] as String)
        .toSet();
    expect(columns, contains('translate_requested'));
    expect(migrated.requests.isTranslateRequested('legacy-req-1'), isFalse);
    migrated.requests.markTranslateRequested('legacy-req-1');
    expect(migrated.requests.isTranslateRequested('legacy-req-1'), isTrue);
  });

  test('GET /api/v1/library serves persisted state with zero KeigoSub calls and actions persist state', () async {
    final db = PhonarrDatabase.inMemory();
    db.works.upsert(
      AsmrWorkRecord(
        externalId: 'persisted-1',
        providerId: 'retail',
        workCode: 'RJ05555555',
        title: 'Persisted Work',
        voiceActors: const <String>[],
        tags: const <String>[],
        isAdult: false,
        relativePath: 'persisted-1',
        trackCount: 2,
        hasScripts: false,
        hasExtras: false,
        extrasCount: 0,
        audioFormat: 'FLAC',
        lrcMode: 'bilingual',
        subtitlesStatus: 'ready',
        subtitlesError: 'old note',
        updatedAt: fixedTimestamp,
      ),
    );

    var keigoHits = 0;
    var failNextSubmit = true;
    var statusMode = 'error';
    var failStatus = false;

    final app = PhonarrApp.create(
      config: PhonarrConfig(
        configDir: path.join(tempDir.path, 'config'),
        dataDir: path.join(tempDir.path, 'data'),
        asmrDir: path.join(tempDir.path, 'data', 'media', 'asmr'),
        doujinshiDir: path.join(tempDir.path, 'data', 'doujinshi'),
        apiKey: 'phonarr-api-key-test',
        keigosubUrl: 'http://keigosub.local:8080',
        keigosubApiKey: 'ks-key',
      ),
      database: db,
      keigoSubHttpClient: MockClient((http.Request request) async {
        keigoHits += 1;
        if (request.url.path == '/api/v1/jobs') {
          if (failNextSubmit) {
            failNextSubmit = false;
            return http.Response(
              jsonEncode(const <String, Object?>{'message': 'GPU busy'}),
              503,
            );
          }
          return http.Response(
            jsonEncode(const <String, Object?>{
              'job_id': 'job-9',
              'status': 'queued',
            }),
            202,
          );
        }
        if (request.url.path == '/api/v1/render-lrc') {
          return http.Response(
            jsonEncode(const <String, Object?>{'ok': true}),
            200,
          );
        }
        if (request.url.path == '/api/v1/status') {
          if (failStatus) {
            return http.Response('offline', 503);
          }
          return http.Response(
            jsonEncode(<String, Object?>{
              'status': statusMode,
              if (statusMode == 'error') 'error': 'Model crashed',
            }),
            200,
          );
        }
        return http.Response('not found', 404);
      }),
    );
    addTearDown(app.close);

    final authHeaders = <String, String>{
      ...issueTestSessionHeaders(db),
      'content-type': 'application/json',
    };

    // Listing library reads persisted columns with zero KeigoSub calls.
    final listResponse = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8090/api/v1/library'),
        headers: authHeaders,
      ),
    );
    expect(listResponse.statusCode, 200);
    expect(keigoHits, 0);
    final listItems =
        (jsonDecode(await listResponse.readAsString())
                as Map<String, Object?>)['items']
            as List<Object?>;
    final capState =
        (listItems.single as Map<String, Object?>)['capabilitiesState']
            as Map<String, Object?>;
    expect(capState['format'], 'FLAC');
    expect(capState['lrcMode'], 'bilingual');
    expect(capState['subtitlesStatus'], 'ready');
    expect(capState['subtitlesError'], 'old note');

    // Failed generate_subtitles persists error state.
    final failGen = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8090/api/v1/library/persisted-1/actions/generate_subtitles?providerId=retail',
        ),
        headers: authHeaders,
        body: '{}',
      ),
    );
    expect(failGen.statusCode, 503);
    var row = db.works.findByKey('retail', 'persisted-1')!;
    expect(row.subtitlesStatus, 'error');
    expect(row.subtitlesError, contains('GPU busy'));

    // Successful generate_subtitles persists queued state and clears error.
    final okGen = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8090/api/v1/library/persisted-1/actions/generate_subtitles?providerId=retail',
        ),
        headers: authHeaders,
        body: jsonEncode(const <String, Object?>{'lrcMode': 'en-only'}),
      ),
    );
    expect(okGen.statusCode, 200);
    row = db.works.findByKey('retail', 'persisted-1')!;
    expect(row.lrcMode, 'en-only');
    expect(row.subtitlesStatus, 'queued');
    expect(row.subtitlesError, isNull);

    // set_lrc_mode persists new mode.
    final setMode = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8090/api/v1/library/persisted-1/actions/set_lrc_mode?providerId=retail',
        ),
        headers: authHeaders,
        body: jsonEncode(const <String, Object?>{'lrcMode': 'bilingual'}),
      ),
    );
    expect(setMode.statusCode, 200);
    expect(db.works.findByKey('retail', 'persisted-1')!.lrcMode, 'bilingual');

    // getLibraryItem persists live error status and message.
    final errStatus = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8090/api/v1/library/persisted-1?providerId=retail',
        ),
        headers: authHeaders,
      ),
    );
    expect(errStatus.statusCode, 200);
    row = db.works.findByKey('retail', 'persisted-1')!;
    expect(row.subtitlesStatus, 'error');
    expect(row.subtitlesError, 'Model crashed');

    // getLibraryItem clears error when status != error.
    statusMode = 'ready';
    final readyStatus = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8090/api/v1/library/persisted-1?providerId=retail',
        ),
        headers: authHeaders,
      ),
    );
    expect(readyStatus.statusCode, 200);
    row = db.works.findByKey('retail', 'persisted-1')!;
    expect(row.subtitlesStatus, 'ready');
    expect(row.subtitlesError, isNull);

    // Transient KeigoSub failure returns 'unavailable' without overwriting DB.
    failStatus = true;
    final offlineStatus = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8090/api/v1/library/persisted-1?providerId=retail',
        ),
        headers: authHeaders,
      ),
    );
    expect(offlineStatus.statusCode, 200);
    final offlineCap =
        (jsonDecode(await offlineStatus.readAsString())
                as Map<String, Object?>)['capabilitiesState']
            as Map<String, Object?>;
    expect(offlineCap['subtitlesStatus'], 'unavailable');
    expect(
      db.works.findByKey('retail', 'persisted-1')!.subtitlesStatus,
      'ready',
    );
  });

  test('colliding externalId disambiguates cleanly with ?providerId= across all 6 library routes', () async {
    final asmrDir = Directory(path.join(tempDir.path, 'data', 'media', 'asmr'));
    final doujinshiDir = Directory(
      path.join(tempDir.path, 'data', 'doujinshi'),
    );
    final db = PhonarrDatabase.inMemory();

    for (final provider in const <String>['prov-a', 'prov-b']) {
      final extrasDir = Directory(
        path.join(asmrDir.path, 'work-$provider', '_extras'),
      );
      await extrasDir.create(recursive: true);
      await File(path.join(extrasDir.path, 'card.jpg'))
          .writeAsBytes(_jpegBytes);
      await File(path.join(extrasDir.path, 'note.txt'))
          .writeAsString('from $provider');
      db.works.upsert(
        AsmrWorkRecord(
          externalId: 'shared-work',
          providerId: provider,
          title: 'Title $provider',
          voiceActors: const <String>[],
          tags: const <String>[],
          isAdult: false,
          relativePath: 'work-$provider',
          trackCount: 1,
          hasScripts: false,
          hasExtras: true,
          extrasCount: 2,
          audioFormat: provider == 'prov-a' ? 'FLAC' : 'MP3',
          updatedAt: fixedTimestamp,
        ),
      );
    }

    final app = PhonarrApp.create(
      config: PhonarrConfig(
        configDir: path.join(tempDir.path, 'config'),
        dataDir: path.join(tempDir.path, 'data'),
        asmrDir: asmrDir.path,
        doujinshiDir: doujinshiDir.path,
        apiKey: 'phonarr-api-key-test',
      ),
      database: db,
    );
    addTearDown(app.close);

    final authHeaders = <String, String>{
      ...issueTestSessionHeaders(db),
      'content-type': 'application/json',
    };

    // Without ?providerId=, all 6 routes return 409 Conflict.
    for (final request in <shelf.Request>[
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8090/api/v1/library/shared-work'),
        headers: authHeaders,
      ),
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8090/api/v1/library/shared-work/actions'),
        headers: authHeaders,
        body: jsonEncode(const <String, Object?>{
          'action': 'export_extras_cbz',
        }),
      ),
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8090/api/v1/library/shared-work/actions/export_extras_cbz',
        ),
        headers: authHeaders,
        body: '{}',
      ),
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8090/api/v1/library/shared-work/extras'),
        headers: authHeaders,
      ),
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8090/api/v1/library/shared-work/extras/export.cbz',
        ),
        headers: authHeaders,
      ),
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8090/api/v1/library/shared-work/extras/note.txt',
        ),
        headers: authHeaders,
      ),
    ]) {
      final response = await app.handler(request);
      expect(
        response.statusCode,
        409,
        reason:
            'Expected 409 without providerId for ${request.method} ${request.url.path}',
      );
    }

    // With ?providerId=prov-b, all 6 routes resolve prov-b cleanly.
    final itemResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8090/api/v1/library/shared-work?providerId=prov-b',
        ),
        headers: authHeaders,
      ),
    );
    expect(itemResp.statusCode, 200);
    expect(
      (jsonDecode(await itemResp.readAsString())
          as Map<String, Object?>)['title'],
      'Title prov-b',
    );

    final actionResp = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8090/api/v1/library/shared-work/actions?providerId=prov-b',
        ),
        headers: authHeaders,
        body: jsonEncode(const <String, Object?>{
          'action': 'export_extras_cbz',
        }),
      ),
    );
    expect(actionResp.statusCode, 200);
    final exportedName =
        ((jsonDecode(await actionResp.readAsString())
                    as Map<String, Object?>)['data']
                as Map<String, Object?>)['fileName']
            as String;
    expect(exportedName, contains('Title prov-b'));

    final namedActionResp = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8090/api/v1/library/shared-work/actions/export_extras_cbz?providerId=prov-a',
        ),
        headers: authHeaders,
        body: '{}',
      ),
    );
    expect(namedActionResp.statusCode, 200);
    final exportedNameA =
        ((jsonDecode(await namedActionResp.readAsString())
                    as Map<String, Object?>)['data']
                as Map<String, Object?>)['fileName']
            as String;
    expect(exportedNameA, contains('Title prov-a'));

    final extrasResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8090/api/v1/library/shared-work/extras?providerId=prov-b',
        ),
        headers: authHeaders,
      ),
    );
    expect(extrasResp.statusCode, 200);
    expect(
      (jsonDecode(await extrasResp.readAsString())
              as Map<String, Object?>)['items']
          as List<Object?>,
      hasLength(2),
    );

    final cbzResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8090/api/v1/library/shared-work/extras/export.cbz?providerId=prov-b',
        ),
        headers: authHeaders,
      ),
    );
    expect(cbzResp.statusCode, 200);
    expect(cbzResp.headers['content-type'], 'application/vnd.comicbook+zip');

    final fileResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8090/api/v1/library/shared-work/extras/note.txt?providerId=prov-b',
        ),
        headers: authHeaders,
      ),
    );
    expect(fileResp.statusCode, 200);
    expect(await fileResp.readAsString(), 'from prov-b');
  });

  test('serves library folder.jpg cover securely, populates coverUrl, and rejects invalid/symlink/traversal/oversized covers', () async {
    final pngBytes = <int>[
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
      0x00,
      0x0D,
    ];
    final asmrDir = Directory(path.join(tempDir.path, 'data', 'media', 'asmr'));
    final doujinshiDir = Directory(
      path.join(tempDir.path, 'data', 'doujinshi'),
    );
    await asmrDir.create(recursive: true);

    // 1. Valid JPEG folder.jpg with spaces in externalId.
    final validDir = Directory(path.join(asmrDir.path, 'Valid Work'));
    await validDir.create(recursive: true);
    await File(path.join(validDir.path, 'folder.jpg')).writeAsBytes(_jpegBytes);

    // 2. Magic-byte detection overrides .jpg extension (PNG content served as image/png).
    final pngDir = Directory(path.join(asmrDir.path, 'Png Work'));
    await pngDir.create(recursive: true);
    await File(path.join(pngDir.path, 'folder.jpg')).writeAsBytes(pngBytes);

    // 3. Only folder.jpg is served (folder.png alone returns 404).
    final missingDir = Directory(path.join(asmrDir.path, 'Missing Cover'));
    await missingDir.create(recursive: true);
    await File(path.join(missingDir.path, 'folder.png')).writeAsBytes(pngBytes);

    // 4. Non-image bytes (SVG) in folder.jpg are rejected with 404.
    final svgDir = Directory(path.join(asmrDir.path, 'Svg Cover'));
    await svgDir.create(recursive: true);
    await File(path.join(svgDir.path, 'folder.jpg'))
        .writeAsString('<svg xmlns="http://www.w3.org/2000/svg"></svg>');

    // 5. Oversized folder.jpg (> 10 MiB default maxCoverBytes) fails closed with 400.
    final oversizedDir = Directory(path.join(asmrDir.path, 'Oversized'));
    await oversizedDir.create(recursive: true);
    final oversizedFile = File(path.join(oversizedDir.path, 'folder.jpg'));
    final raf = await oversizedFile.open(mode: FileMode.write);
    try {
      await raf.writeFrom(_jpegBytes);
      await raf.setPosition(10 * 1024 * 1024);
      await raf.writeByte(0x00);
    } finally {
      await raf.close();
    }

    // 6. Disambiguated shared externalId across two providers.
    final provADir = Directory(path.join(asmrDir.path, 'Shared A'));
    final provBDir = Directory(path.join(asmrDir.path, 'Shared B'));
    await provADir.create(recursive: true);
    await provBDir.create(recursive: true);
    await File(path.join(provADir.path, 'folder.jpg')).writeAsBytes(_jpegBytes);
    await File(path.join(provBDir.path, 'folder.jpg')).writeAsBytes(pngBytes);

    // 7. Intra-root symlinked folder.jpg and symlinked work dir (when OS permits).
    final symlinkCoverDir = Directory(path.join(asmrDir.path, 'Symlink Cov'));
    await symlinkCoverDir.create(recursive: true);
    final symlinkWorkPath = path.join(asmrDir.path, 'Symlink Work');
    var coverLinkCreated = false;
    var workLinkCreated = false;
    try {
      await Link(path.join(symlinkCoverDir.path, 'folder.jpg'))
          .create(path.join(validDir.path, 'folder.jpg'));
      coverLinkCreated = true;
    } on FileSystemException {
      // Windows without Developer Mode/elevation may disallow symlinks.
    }
    final nestedTargetDir = Directory(
      path.join(asmrDir.path, 'RealGroup', 'NestedWork'),
    );
    await nestedTargetDir.create(recursive: true);
    await File(path.join(nestedTargetDir.path, 'folder.jpg'))
        .writeAsBytes(_jpegBytes);
    final intermediateGroupLinkPath = path.join(asmrDir.path, 'LinkedGroup');
    var intermediateLinkCreated = false;
    try {
      await Link(symlinkWorkPath).create(validDir.path);
      workLinkCreated = true;
    } on FileSystemException {
      // Windows without Developer Mode/elevation may disallow symlinks.
    }
    try {
      await Link(intermediateGroupLinkPath)
          .create(path.join(asmrDir.path, 'RealGroup'));
      intermediateLinkCreated = true;
    } on FileSystemException {
      // Windows without Developer Mode/elevation may disallow symlinks.
    }

    final db = PhonarrDatabase.inMemory();
    for (final record in <AsmrWorkRecord>[
      AsmrWorkRecord(
        externalId: 'Valid Work (JP)',
        providerId: 'local',
        title: 'Valid Work',
        voiceActors: const <String>[],
        tags: const <String>[],
        isAdult: false,
        relativePath: 'Valid Work',
        trackCount: 1,
        hasScripts: false,
        hasExtras: false,
        extrasCount: 0,
        updatedAt: fixedTimestamp,
      ),
      AsmrWorkRecord(
        externalId: 'png-work',
        providerId: 'local',
        title: 'Png Work',
        voiceActors: const <String>[],
        tags: const <String>[],
        isAdult: false,
        relativePath: 'Png Work',
        trackCount: 1,
        hasScripts: false,
        hasExtras: false,
        extrasCount: 0,
        updatedAt: fixedTimestamp,
      ),
      AsmrWorkRecord(
        externalId: 'missing-cover',
        providerId: 'local',
        title: 'Missing Cover',
        voiceActors: const <String>[],
        tags: const <String>[],
        isAdult: false,
        relativePath: 'Missing Cover',
        trackCount: 1,
        hasScripts: false,
        hasExtras: false,
        extrasCount: 0,
        updatedAt: fixedTimestamp,
      ),
      AsmrWorkRecord(
        externalId: 'svg-cover',
        providerId: 'local',
        title: 'Svg Cover',
        voiceActors: const <String>[],
        tags: const <String>[],
        isAdult: false,
        relativePath: 'Svg Cover',
        trackCount: 1,
        hasScripts: false,
        hasExtras: false,
        extrasCount: 0,
        updatedAt: fixedTimestamp,
      ),
      AsmrWorkRecord(
        externalId: 'oversized-cover',
        providerId: 'local',
        title: 'Oversized Cover',
        voiceActors: const <String>[],
        tags: const <String>[],
        isAdult: false,
        relativePath: 'Oversized',
        trackCount: 1,
        hasScripts: false,
        hasExtras: false,
        extrasCount: 0,
        updatedAt: fixedTimestamp,
      ),
      AsmrWorkRecord(
        externalId: 'traversal-work',
        providerId: 'local',
        title: 'Traversal',
        voiceActors: const <String>[],
        tags: const <String>[],
        isAdult: false,
        relativePath: '../outside',
        trackCount: 1,
        hasScripts: false,
        hasExtras: false,
        extrasCount: 0,
        updatedAt: fixedTimestamp,
      ),
      AsmrWorkRecord(
        externalId: 'dup-id',
        providerId: 'prov-a',
        title: 'Dup A',
        voiceActors: const <String>[],
        tags: const <String>[],
        isAdult: false,
        relativePath: 'Shared A',
        trackCount: 1,
        hasScripts: false,
        hasExtras: false,
        extrasCount: 0,
        updatedAt: fixedTimestamp,
      ),
      AsmrWorkRecord(
        externalId: 'dup-id',
        providerId: 'prov-b',
        title: 'Dup B',
        voiceActors: const <String>[],
        tags: const <String>[],
        isAdult: false,
        relativePath: 'Shared B',
        trackCount: 1,
        hasScripts: false,
        hasExtras: false,
        extrasCount: 0,
        updatedAt: fixedTimestamp,
      ),
      AsmrWorkRecord(
        externalId: 'symlink-cover',
        providerId: 'local',
        title: 'Symlink Cover',
        voiceActors: const <String>[],
        tags: const <String>[],
        isAdult: false,
        relativePath: 'Symlink Cov',
        trackCount: 1,
        hasScripts: false,
        hasExtras: false,
        extrasCount: 0,
        updatedAt: fixedTimestamp,
      ),
      AsmrWorkRecord(
        externalId: 'symlink-work',
        providerId: 'local',
        title: 'Symlink Work',
        voiceActors: const <String>[],
        tags: const <String>[],
        isAdult: false,
        relativePath: 'Symlink Work',
        trackCount: 1,
        hasScripts: false,
        hasExtras: false,
        extrasCount: 0,
        updatedAt: fixedTimestamp,
      ),
      AsmrWorkRecord(
        externalId: 'symlink-intermediate',
        providerId: 'local',
        title: 'Symlink Intermediate',
        voiceActors: const <String>[],
        tags: const <String>[],
        isAdult: false,
        relativePath: 'LinkedGroup/NestedWork',
        trackCount: 1,
        hasScripts: false,
        hasExtras: false,
        extrasCount: 0,
        updatedAt: fixedTimestamp,
      ),
      AsmrWorkRecord(
        externalId: 'symlink-intermediate-trimmed',
        providerId: 'local',
        title: 'Symlink Intermediate Leading Space',
        voiceActors: const <String>[],
        tags: const <String>[],
        isAdult: false,
        relativePath: ' LinkedGroup/NestedWork',
        trackCount: 1,
        hasScripts: false,
        hasExtras: false,
        extrasCount: 0,
        updatedAt: fixedTimestamp,
      ),
    ]) {
      db.works.upsert(record);
    }

    final app = PhonarrApp.create(
      config: PhonarrConfig(
        configDir: path.join(tempDir.path, 'config'),
        dataDir: path.join(tempDir.path, 'data'),
        asmrDir: asmrDir.path,
        doujinshiDir: doujinshiDir.path,
        apiKey: 'phonarr-api-key-test',
      ),
      database: db,
    );
    addTearDown(app.close);

    final authHeaders = issueTestSessionHeaders(db);

    // GET /api/v1/library populates coverUrl matching Inkarr convention.
    final listResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8090/api/v1/library'),
        headers: authHeaders,
      ),
    );
    expect(listResp.statusCode, 200);
    final items =
        ((jsonDecode(await listResp.readAsString())
                    as Map<String, Object?>)['items']
                as List<Object?>)
            .cast<Map<String, Object?>>();
    final validItem = items.firstWhere(
      (item) => item['externalId'] == 'Valid Work (JP)',
    );
    expect(
      validItem['coverUrl'],
      '/api/v1/library/${Uri.encodeComponent('Valid Work (JP)')}/cover?providerId=local',
    );

    // Auth required.
    final unauthResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8090${validItem['coverUrl']}'),
      ),
    );
    expect(unauthResp.statusCode, 401);

    // Valid JPEG folder.jpg returns 200 with strict headers.
    final validResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8090${validItem['coverUrl']}'),
        headers: authHeaders,
      ),
    );
    expect(validResp.statusCode, 200);
    expect(validResp.headers['content-type'], 'image/jpeg');
    expect(validResp.headers['x-content-type-options'], 'nosniff');
    expect(
      validResp.headers['content-security-policy'],
      sandboxAssetContentSecurityPolicy,
    );
    expect(validResp.headers['cache-control'], 'private, no-store');
    expect(await validResp.read().expand((c) => c).toList(), _jpegBytes);

    // Magic-byte detection overrides .jpg extension.
    final pngResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8090/api/v1/library/png-work/cover?providerId=local',
        ),
        headers: authHeaders,
      ),
    );
    expect(pngResp.statusCode, 200);
    expect(pngResp.headers['content-type'], 'image/png');
    expect(await pngResp.read().expand((c) => c).toList(), pngBytes);

    // Missing folder.jpg (even when folder.png exists) returns 404.
    expect(
      (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'http://localhost:8090/api/v1/library/missing-cover/cover?providerId=local',
          ),
          headers: authHeaders,
        ),
      )).statusCode,
      404,
    );

    // Unknown work returns 404.
    expect(
      (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8090/api/v1/library/unknown/cover'),
          headers: authHeaders,
        ),
      )).statusCode,
      404,
    );

    // Non-image bytes in folder.jpg are rejected with 404.
    expect(
      (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'http://localhost:8090/api/v1/library/svg-cover/cover?providerId=local',
          ),
          headers: authHeaders,
        ),
      )).statusCode,
      404,
    );

    // Oversized file fails closed with 400.
    expect(
      (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'http://localhost:8090/api/v1/library/oversized-cover/cover?providerId=local',
          ),
          headers: authHeaders,
        ),
      )).statusCode,
      400,
    );

    // Traversal relativePath returns 403.
    expect(
      (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'http://localhost:8090/api/v1/library/traversal-work/cover?providerId=local',
          ),
          headers: authHeaders,
        ),
      )).statusCode,
      403,
    );

    // Ambiguous externalId without providerId returns 409; with providerId resolves cleanly.
    expect(
      (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8090/api/v1/library/dup-id/cover'),
          headers: authHeaders,
        ),
      )).statusCode,
      409,
    );
    final dupBResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8090/api/v1/library/dup-id/cover?providerId=prov-b',
        ),
        headers: authHeaders,
      ),
    );
    expect(dupBResp.statusCode, 200);
    expect(dupBResp.headers['content-type'], 'image/png');

    // Symlinked cover and symlinked work dir return 403 when OS permits creating links.
    if (coverLinkCreated) {
      expect(
        (await app.handler(
          shelf.Request(
            'GET',
            Uri.parse(
              'http://localhost:8090/api/v1/library/symlink-cover/cover?providerId=local',
            ),
            headers: authHeaders,
          ),
        )).statusCode,
        403,
      );
    }
    if (workLinkCreated) {
      expect(
        (await app.handler(
          shelf.Request(
            'GET',
            Uri.parse(
              'http://localhost:8090/api/v1/library/symlink-work/cover?providerId=local',
            ),
            headers: authHeaders,
          ),
        )).statusCode,
        403,
      );
    }
    if (intermediateLinkCreated) {
      expect(
        (await app.handler(
          shelf.Request(
            'GET',
            Uri.parse(
              'http://localhost:8090/api/v1/library/symlink-intermediate/cover?providerId=local',
            ),
            headers: authHeaders,
          ),
        )).statusCode,
        403,
      );
      expect(
        (await app.handler(
          shelf.Request(
            'GET',
            Uri.parse(
              'http://localhost:8090/api/v1/library/symlink-intermediate-trimmed/cover?providerId=local',
            ),
            headers: authHeaders,
          ),
        )).statusCode,
        403,
      );
    }
  });

  test(
    'enforces X-Api-Key Fulfillment allowlist and denies releaseOverride',
    () async {
      final db = PhonarrDatabase.inMemory();
      final app = PhonarrApp.create(
        config: PhonarrConfig(
          configDir: path.join(tempDir.path, 'scope_config'),
          dataDir: path.join(tempDir.path, 'scope_data'),
          asmrDir: path.join(tempDir.path, 'scope_data', 'asmr'),
          doujinshiDir: path.join(tempDir.path, 'scope_data', 'doujinshi'),
          apiKey: 'phonarr-machine-key',
        ),
        database: db,
      );
      addTearDown(app.close);

      const apiKeyHeaders = <String, String>{
        'x-api-key': 'phonarr-machine-key',
      };
      final sessionHeaders = issueTestSessionHeaders(db);

      for (final route in const <String>[
        '/api/v1/catalog/browse',
        '/api/v1/catalog/search?query=abc',
        '/api/v1/releases/search?query=abc',
        '/api/v1/library',
        '/api/v1/queue',
        '/api/v1/extensions',
        '/api/v1/settings',
        '/api/v1/system/summary',
        '/api-docs',
      ]) {
        final response = await app.handler(
          shelf.Request(
            'GET',
            Uri.parse('http://localhost:8090$route'),
            headers: apiKeyHeaders,
          ),
        );
        expect(response.statusCode, 403, reason: 'route=$route');
        expect(
          (jsonDecode(await response.readAsString())
              as Map<String, Object?>)['error'],
          containsPair('code', 'api_key_scope_denied'),
          reason: 'route=$route',
        );
      }

      expect(
        (await app.handler(
          shelf.Request(
            'GET',
            Uri.parse('http://localhost:8090/api/v1/system/summary'),
            headers: sessionHeaders,
          ),
        )).statusCode,
        200,
      );

      expect(
        (await app.handler(
          shelf.Request(
            'GET',
            Uri.parse('http://localhost:8090/api/v1/system/status'),
            headers: apiKeyHeaders,
          ),
        )).statusCode,
        200,
      );

      final overrideResp = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8090/api/v1/requests'),
          headers: <String, String>{
            ...apiKeyHeaders,
            'content-type': 'application/json',
          },
          body: jsonEncode(const <String, Object?>{
            'externalId': 'RJ01',
            'title': 'Override Attempt',
            'requestedBy': 'uniseerr',
            'releaseOverride': <String, Object?>{'guid': 'g1', 'indexerId': 1},
          }),
        ),
      );
      expect(overrideResp.statusCode, 403);
      expect(
        (jsonDecode(await overrideResp.readAsString())
            as Map<String, Object?>)['error'],
        containsPair('code', 'api_key_release_override_denied'),
      );

      final create1 = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8090/api/v1/requests'),
          headers: <String, String>{
            ...apiKeyHeaders,
            'content-type': 'application/json',
          },
          body: jsonEncode(const <String, Object?>{
            'externalId': 'RJ02',
            'title': 'Allowed One',
            'requestedBy': 'uniseerr',
            'isAdult': true,
            'translate': true,
          }),
        ),
      );
      expect(create1.statusCode, 202);
      final reqId1 =
          (jsonDecode(await create1.readAsString())
                  as Map<String, Object?>)['remoteRequestId']
              as String;
      expect(db.requests.findById(reqId1)!.isAdult, isTrue);

      expect(
        (await app.handler(
          shelf.Request(
            'GET',
            Uri.parse('http://localhost:8090/api/v1/requests?ids=$reqId1'),
            headers: apiKeyHeaders,
          ),
        )).statusCode,
        200,
      );
      expect(
        (await app.handler(
          shelf.Request(
            'GET',
            Uri.parse(
              'http://localhost:8090/api/v1/requests/status?ids=$reqId1',
            ),
            headers: apiKeyHeaders,
          ),
        )).statusCode,
        200,
      );
      expect(
        (await app.handler(
          shelf.Request(
            'DELETE',
            Uri.parse('http://localhost:8090/api/v1/requests/$reqId1'),
            headers: apiKeyHeaders,
          ),
        )).statusCode,
        200,
      );

      final create2 = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8090/api/v1/requests'),
          headers: <String, String>{
            ...apiKeyHeaders,
            'content-type': 'application/json',
          },
          body: jsonEncode(const <String, Object?>{
            'externalId': 'RJ03',
            'title': 'Allowed Two',
            'requestedBy': 'uniseerr',
          }),
        ),
      );
      expect(create2.statusCode, 202);
      final reqId2 =
          (jsonDecode(await create2.readAsString())
                  as Map<String, Object?>)['remoteRequestId']
              as String;
      expect(
        (await app.handler(
          shelf.Request(
            'POST',
            Uri.parse('http://localhost:8090/api/v1/requests/$reqId2/cancel'),
            headers: <String, String>{
              ...apiKeyHeaders,
              'content-type': 'application/json',
            },
            body: '{}',
          ),
        )).statusCode,
        200,
      );
    },
  );

  test('Slice 2 hardening: redact KeigoSub errors, reject symlink targetPath, pass source phonarr, preserve last_synced_at, wrap runner FormatException', () async {
    const ksSecret = 'ks-super-secret-token-77';
    final db = PhonarrDatabase.inMemory();
    addTearDown(db.close);

    // 1. ExtensionRepositoryStore.upsertRepository preserves last_synced_at when null.
    db.extensions.upsertRepository(
      const ExtensionRepository(
        id: 'repo-sync-keep',
        name: 'Sync Keep',
        indexUrl: 'https://repo.example.com/keep.json',
        enabled: true,
        lastSyncedAt: '2026-12-01T00:00:00.000000Z',
        createdAt: '2026-11-01T00:00:00.000000Z',
      ),
    );
    db.extensions.upsertRepository(
      const ExtensionRepository(
        id: 'repo-sync-keep',
        name: 'Sync Keep Renamed',
        indexUrl: 'https://repo.example.com/keep.json',
        enabled: true,
        lastSyncedAt: null,
        createdAt: '2026-11-01T00:00:00.000000Z',
      ),
    );
    expect(
      db.extensions.getRepository('repo-sync-keep')!.lastSyncedAt,
      '2026-12-01T00:00:00.000000Z',
    );

    // 2. RunnerRpcClient wraps FormatException into UpstreamError.
    final badRunner = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8091',
      token: 'runner-tok',
      httpClient: MockClient((_) async => http.Response('{"bad":true}', 200)),
    );
    addTearDown(badRunner.close);
    await expectLater(
      badRunner.getWorkDetail(stagedId: 'st-1', externalId: 'w-1'),
      throwsA(isA<UpstreamError>()),
    );
    await expectLater(
      badRunner.getDownloadPlan(stagedId: 'st-1', externalId: 'w-1'),
      throwsA(isA<UpstreamError>()),
    );

    // 3. FulfillmentService.runLibraryAction('generate_subtitles') passes source: 'phonarr',
    // redacts subtitles_error, and rejects symlinked targetPath.
    final asmrDir = Directory(path.join(tempDir.path, 's2_asmr'))
      ..createSync(recursive: true);
    final workDir = Directory(path.join(asmrDir.path, 'work-ok'))
      ..createSync(recursive: true);
    await File(path.join(workDir.path, '01.flac')).writeAsBytes(<int>[1, 2]);
    db.works.upsert(
      const AsmrWorkRecord(
        externalId: 'W-OK',
        providerId: 'local',
        title: 'Work OK',
        voiceActors: <String>[],
        tags: <String>[],
        isAdult: false,
        relativePath: 'work-ok',
        trackCount: 1,
        hasScripts: false,
        hasExtras: false,
        extrasCount: 0,
        updatedAt: fixedTimestamp,
      ),
    );

    String? seenSource;
    final redactor = SecretRedactor(<String>[ksSecret]);
    final ksClient = KeigoSubClient(
      baseUrl: 'http://keigosub.local:8080',
      apiKey: ksSecret,
      redactor: redactor,
      httpClient: MockClient((http.Request request) async {
        final body = jsonDecode(request.body) as Map<String, Object?>;
        seenSource = body['source'] as String?;
        return http.Response('rejected with $ksSecret', 502);
      }),
    );
    addTearDown(ksClient.close);

    final jellyfin = JellyfinNotifier(baseUrl: null, apiKey: null);
    addTearDown(jellyfin.dispose);
    final promotion = LibraryPromotionService(
      database: db,
      asmrImporter: AsmrImporter(
        asmrDirectory: asmrDir,
        audioProcessor: AudioProcessor(
          commandRunner: (executable, arguments) async {
            if (executable == 'ffmpeg') {
              await File(arguments.last).writeAsBytes(<int>[1, 2, 3]);
            }
            return ProcessResult(0, 0, '', '');
          },
        ),
      ),
      jellyfinNotifier: jellyfin,
      keigoSubClient: ksClient,
      redactor: redactor,
    );
    final fulfillment = FulfillmentService(
      database: db,
      asmrDirectory: asmrDir,
      extensionService: ExtensionService(
        database: db,
        extensionsDirectory: Directory(path.join(tempDir.path, 's2_ext')),
        runnerClient: badRunner,
        secretRedactor: redactor,
      ),
      runnerClient: badRunner,
      coverCacheService: CoverCacheService(
        coversDirectory: Directory(path.join(tempDir.path, 's2_cov')),
        fetchRunnerMedia: (_) async => throw UnimplementedError(),
        redactor: redactor,
      ),
      prowlarrClient: null,
      libraryPromotionService: promotion,
      extrasService: ExtrasService(
        asmrDirectory: asmrDir,
        doujinshiDirectory: Directory(path.join(tempDir.path, 's2_doujin')),
        database: db,
      ),
      jellyfinNotifier: jellyfin,
      keigoSubClient: ksClient,
      webhookDispatcher: WebhookDispatcher(
        webhookUrl: null,
        webhookSecret: null,
        instanceId: 'phonarr',
      ),
      redactor: redactor,
    );

    await expectLater(
      fulfillment.runLibraryAction(
        externalId: 'W-OK',
        providerId: 'local',
        action: 'generate_subtitles',
      ),
      throwsA(
        isA<UpstreamError>().having(
          (error) => error.message,
          'message',
          allOf(contains('[REDACTED]'), isNot(contains(ksSecret))),
        ),
      ),
    );
    expect(seenSource, 'phonarr');
    final errRow = db.works.findByKey('local', 'W-OK')!;
    expect(errRow.subtitlesError, contains('[REDACTED]'));
    expect(errRow.subtitlesError, isNot(contains(ksSecret)));

    // 4. LibraryPromotionService.importWork redacts secret in warnings and DB.
    final importSrc = Directory(path.join(tempDir.path, 's2_import_src'))
      ..createSync(recursive: true);
    await File(path.join(importSrc.path, '01.flac')).writeAsBytes(<int>[1, 2]);
    final importResult = await promotion.importWork(
      AsmrImportRequest(
        providerId: 'local',
        externalId: 'W-IMP',
        title: 'Import Redact',
        sourceDirectory: importSrc,
        requestTranslation: true,
      ),
    );
    expect(importResult.warnings.join('\n'), isNot(contains(ksSecret)));
    expect(importResult.warnings.join('\n'), contains('[REDACTED]'));
    expect(
      db.works.findByKey('local', 'W-IMP')!.subtitlesError,
      isNot(contains(ksSecret)),
    );

    // 5. generate_subtitles rejects symlinked targetPath.
    final symTarget = Directory(path.join(tempDir.path, 's2_outside'))
      ..createSync(recursive: true);
    var createdLink = false;
    try {
      await Link(path.join(asmrDir.path, 'work-sym')).create(symTarget.path);
      createdLink = true;
    } on FileSystemException {
      // Windows without Developer Mode/elevation may disallow symlinks.
    }
    if (createdLink) {
      db.works.upsert(
        const AsmrWorkRecord(
          externalId: 'W-SYM',
          providerId: 'local',
          title: 'Work Sym',
          voiceActors: <String>[],
          tags: <String>[],
          isAdult: false,
          relativePath: 'work-sym',
          trackCount: 1,
          hasScripts: false,
          hasExtras: false,
          extrasCount: 0,
          updatedAt: fixedTimestamp,
        ),
      );
      await expectLater(
        fulfillment.runLibraryAction(
          externalId: 'W-SYM',
          providerId: 'local',
          action: 'generate_subtitles',
        ),
        throwsA(isA<ForbiddenError>()),
      );
    }
  });

  test('getLibraryItem redacts secrets in KeigoSub subtitles_error before persisting and returning (P4-B2)', () async {
    const leakSecret = 'ks-leak-token-999';
    final redactor = SecretRedactor()..register(leakSecret);
    final db = PhonarrDatabase.inMemory();
    db.works.upsert(
      const AsmrWorkRecord(
        externalId: 'RJ08888888',
        providerId: 'retail',
        workCode: 'RJ08888888',
        title: 'Error Redaction Work',
        voiceActors: <String>[],
        tags: <String>[],
        isAdult: false,
        relativePath: 'work-redact',
        trackCount: 1,
        hasScripts: false,
        hasExtras: false,
        extrasCount: 0,
        updatedAt: fixedTimestamp,
      ),
    );

    final app = PhonarrApp.create(
      config: PhonarrConfig(
        configDir: path.join(tempDir.path, 'redact_cfg'),
        dataDir: path.join(tempDir.path, 'redact_data'),
        asmrDir: path.join(tempDir.path, 'redact_data', 'media', 'asmr'),
        doujinshiDir: path.join(tempDir.path, 'redact_data', 'doujinshi'),
        apiKey: 'phonarr-api-key-test',
        runnerUrl: 'http://runner.internal:8091',
        runnerToken: 'runner-token',
        keigosubUrl: 'http://keigosub.local:8080',
        keigosubApiKey: 'ks-key',
      ),
      database: db,
      redactor: redactor,
      keigoSubHttpClient: MockClient((http.Request request) async {
        if (request.url.path == '/api/v1/status') {
          return http.Response(
            jsonEncode(const <String, Object?>{
              'status': 'error',
              'error': 'boom $leakSecret',
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        }
        return http.Response('not found', 404);
      }),
    );
    addTearDown(app.close);

    final authHeaders = issueTestSessionHeaders(db);
    final response = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8090/api/v1/library/RJ08888888'),
        headers: authHeaders,
      ),
    );
    expect(response.statusCode, 200);
    final rawBody = await response.readAsString();
    expect(rawBody, isNot(contains(leakSecret)));
    final json = jsonDecode(rawBody) as Map<String, Object?>;
    final capabilities = json['capabilitiesState'] as Map<String, Object?>;
    expect(capabilities['subtitlesStatus'], 'error');
    expect(capabilities['subtitlesError'], contains('[REDACTED]'));

    final persisted = db.works.findByKey('retail', 'RJ08888888')!;
    expect(persisted.subtitlesError, contains('[REDACTED]'));
    expect(persisted.subtitlesError, isNot(contains(leakSecret)));
  });

  test('PhonarrApp.create rolls back owned DB without closing caller DB on mid-construction failure', () async {
    final callerDb = PhonarrDatabase.inMemory();
    addTearDown(callerDb.close);

    expect(
      () => PhonarrApp.create(
        config: PhonarrConfig(
          configDir: path.join(tempDir.path, 'fail_cfg'),
          dataDir: path.join(tempDir.path, 'fail_data'),
          asmrDir: path.join(tempDir.path, 'fail_data', 'media', 'asmr'),
          doujinshiDir: path.join(tempDir.path, 'fail_data', 'doujinshi'),
          apiKey: 'phonarr-api-key-test',
          runnerUrl: 'http://runner.internal:8091',
          runnerToken: 'runner-token',
          prowlarrUrl: 'ftp://invalid.example',
          prowlarrApiKey: 'key',
        ),
        database: callerDb,
      ),
      throwsA(isA<ArgumentError>()),
    );
    expect(callerDb.manager.database.select('SELECT 1 AS ok').single['ok'], 1);

    final ownedConfig = PhonarrConfig(
      configDir: path.join(tempDir.path, 'owned_fail_cfg'),
      dataDir: path.join(tempDir.path, 'owned_fail_data'),
      asmrDir: path.join(tempDir.path, 'owned_fail_data', 'media', 'asmr'),
      doujinshiDir: path.join(tempDir.path, 'owned_fail_data', 'doujinshi'),
      apiKey: 'phonarr-api-key-test',
      runnerUrl: 'http://runner.internal:8091',
      runnerToken: 'runner-token',
      prowlarrUrl: 'ftp://invalid.example',
      prowlarrApiKey: 'key',
    );
    expect(
      () => PhonarrApp.create(config: ownedConfig),
      throwsA(isA<ArgumentError>()),
    );
    final dbFile = File(ownedConfig.databasePath);
    expect(dbFile.existsSync(), isTrue);
    // Confirm SQLite handle was closed cleanly (deletable on Windows).
    dbFile.deleteSync();
    expect(dbFile.existsSync(), isFalse);
  });

  test('ExtrasService rejects oversized extra files and CBZ exports with bounded reads', () async {
    final asmrDir = Directory(path.join(tempDir.path, 'extras_asmr'));
    final doujinshiDir = Directory(path.join(tempDir.path, 'extras_doujin'));
    final extrasDir = Directory(
      path.join(asmrDir.path, '[RJ09999999] Bounded', '_extras'),
    );
    await extrasDir.create(recursive: true);

    final db = PhonarrDatabase.inMemory();
    addTearDown(db.close);
    db.works.upsert(
      const AsmrWorkRecord(
        externalId: 'RJ09999999',
        providerId: 'retail',
        workCode: 'RJ09999999',
        title: 'Bounded',
        voiceActors: <String>[],
        tags: <String>[],
        relativePath: '[RJ09999999] Bounded',
        trackCount: 0,
        hasScripts: false,
        hasExtras: true,
        extrasCount: 2,
        isAdult: false,
        updatedAt: fixedTimestamp,
      ),
    );

    final twelveBytes = <int>[..._jpegBytes, 1, 2, 3, 4];
    await File(path.join(extrasDir.path, '01.jpg')).writeAsBytes(twelveBytes);
    await File(path.join(extrasDir.path, '02.jpg')).writeAsBytes(twelveBytes);

    final singleLimited = ExtrasService(
      asmrDirectory: asmrDir,
      doujinshiDirectory: doujinshiDir,
      database: db,
      maxSingleExtraBytes: 10,
      maxCbzTotalBytes: 30,
    );
    await expectLater(
      singleLimited.readExtraFile('RJ09999999', '01.jpg', providerId: 'retail'),
      throwsA(
        isA<ValidationError>().having(
          (e) => e.message,
          'message',
          'Extra file exceeds maximum allowed size of 10 bytes.',
        ),
      ),
    );
    await expectLater(
      singleLimited.buildExtrasCbzBytes('RJ09999999', providerId: 'retail'),
      throwsA(
        isA<ValidationError>().having(
          (e) => e.message,
          'message',
          'Extra file exceeds maximum allowed size of 10 bytes.',
        ),
      ),
    );

    final totalLimited = ExtrasService(
      asmrDirectory: asmrDir,
      doujinshiDirectory: doujinshiDir,
      database: db,
      maxSingleExtraBytes: 12,
      maxCbzTotalBytes: 20,
    );
    final singleServed = await totalLimited.readExtraFile(
      'RJ09999999',
      '01.jpg',
      providerId: 'retail',
    );
    expect(singleServed.bytes, twelveBytes);
    await expectLater(
      totalLimited.buildExtrasCbzBytes('RJ09999999', providerId: 'retail'),
      throwsA(
        isA<ValidationError>().having(
          (e) => e.message,
          'message',
          'Extras CBZ export exceeds maximum total size of 20 bytes.',
        ),
      ),
    );
  });
}
