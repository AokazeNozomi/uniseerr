import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkarr/inkarr.dart';
import 'package:path/path.dart' as path;
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:uniseerr_providers/uniseerr_providers.dart';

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
  const coverHost = 's4.anilist.co';

  late Directory tempDir;

  setUp(() {
    tempDir = createPackageTestTempDir('inkarr_api_test_');
  });

  test('Fulfillment v1 routes, Prowlarr [7000, 7030], KomgaNotifier, sandbox CSP, and OpenAPI parity', () async {
    final prowlarrQueries = <Uri>[];
    final komgaCalls = <String>[];
    final mangaDir = Directory(
      path.join(tempDir.path, 'data', 'media', 'manga'),
    );
    final doujinshiDir = Directory(
      path.join(tempDir.path, 'data', 'doujinshi'),
    );
    final sourceDir = Directory(path.join(tempDir.path, 'source'));
    await sourceDir.create(recursive: true);
    await File(path.join(sourceDir.path, '0001.jpg')).writeAsBytes(_jpegBytes);

    final db = InkarrDatabase.inMemory();
    final openApiPath = path.normalize(
      path.join(Directory.current.path, '..', 'docs', 'api', 'openapi.yaml'),
    );
    final openApiYaml = await File(openApiPath).readAsString();

    final staticDir = Directory(path.join(tempDir.path, 'static'));
    final swaggerDir = Directory(path.join(staticDir.path, 'swagger-ui'));
    await swaggerDir.create(recursive: true);
    await File(path.join(swaggerDir.path, 'swagger-ui.css'))
        .writeAsString('.swagger-ui { color: black; }');
    await File(path.join(swaggerDir.path, 'swagger-ui-bundle.js'))
        .writeAsString('window.SwaggerUIBundle = function() {};');
    await File(path.join(swaggerDir.path, 'secret.txt'))
        .writeAsString('not-allowlisted');

    final config = InkarrConfig(
      configDir: path.join(tempDir.path, 'config'),
      dataDir: path.join(tempDir.path, 'data'),
      mangaDir: mangaDir.path,
      doujinshiDir: doujinshiDir.path,
      apiKey: 'inkarr-api-key-test',
      prowlarrUrl: 'http://prowlarr.local:9696',
      prowlarrApiKey: 'prowlarr-key',
      komgaUrl: 'http://komga.local:25600',
      komgaApiKey: 'komga-key',
      komgaLibraryId: 'komga-lib-1',
      staticDir: staticDir.path,
    );

    final app = InkarrApp.create(
      config: config,
      database: db,
      openApiSpecPath: openApiPath,
      prowlarrHttpClient: MockClient((http.Request request) async {
        prowlarrQueries.add(request.url);
        return http.Response(
          jsonEncode(<Map<String, Object?>>[
            <String, Object?>{
              'guid': 'nzb-manga-1',
              'indexerId': 2,
              'indexer': 'MangaIndexer',
              'title': '[RJ01234567] Test Doujin CBZ',
              'size': 250000000,
              'protocol': 'usenet',
            },
          ]),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      }),
      komgaHttpClient: MockClient((http.Request request) async {
        komgaCalls.add('${request.method} ${request.url.path}');
        expect(request.headers['x-api-key'], 'komga-key');
        return http.Response('', 202);
      }),
      coverHttpClient: MockClient((http.Request request) async {
        return http.Response.bytes(_jpegBytes, 200);
      }),
      aniListHttpClient: MockClient((http.Request request) async {
        return http.Response(
          jsonEncode(<String, Object?>{
            'data': <String, Object?>{
              'Media': <String, Object?>{
                'id': 777,
                'isAdult': false,
                'siteUrl': 'https://anilist.co/manga/777',
                'countryOfOrigin': 'JP',
                'title': const <String, Object?>{'english': 'Hydrated Manga'},
                'genres': const <String>['Fantasy'],
              },
            },
          }),
          200,
        );
      }),
    );
    addTearDown(app.close);

    // Seed one packaged CBZ work in library.
    await app.libraryService.packageAndRecord(
      CbzPackageRequest(
        providerId: 'local',
        externalId: 'RJ01234567',
        title: 'Test Doujin',
        authors: const <String>['Author A'],
        isAdult: true,
        isOneshot: true,
        sourceDirectory: sourceDir,
      ),
    );

    final authHeaders = issueTestSessionHeaders(db);

    // OpenAPI 3.1 route & tag coverage gate.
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

    // Healthz is public; /api-docs requires authentication.
    expect(
      (await app.handler(
        shelf.Request('GET', Uri.parse('http://localhost:8092/healthz')),
      )).statusCode,
      200,
    );
    expect(
      (await app.handler(
        shelf.Request('GET', Uri.parse('http://localhost:8092/api-docs')),
      )).statusCode,
      401,
    );
    final docsResponse = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8092/api-docs'),
        headers: authHeaders,
      ),
    );
    expect(docsResponse.statusCode, 200);
    expect(await docsResponse.readAsString(), isNot(contains('https://')));
    expect(
      docsResponse.headers['content-security-policy'],
      contains("script-src 'self'"),
    );

    final initScript = await (await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8092/api-docs/swagger-init.js'),
        headers: authHeaders,
      ),
    )).readAsString();
    expect(initScript, contains('validatorUrl: null'));
    expect(initScript, contains('persistAuthorization: false'));

    // /swagger-ui/* requires auth, serves only the allowlist, and blocks fallback.
    expect(
      (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/swagger-ui/swagger-ui.css'),
        ),
      )).statusCode,
      401,
    );
    expect(
      (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/swagger-ui/swagger-ui-bundle.js'),
        ),
      )).statusCode,
      401,
    );
    expect(
      (await app.handler(
        shelf.Request('GET', Uri.parse('http://localhost:8092/swagger-ui')),
      )).statusCode,
      404,
    );
    expect(
      (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/Swagger-UI/swagger-ui-bundle.js'),
        ),
      )).statusCode,
      404,
    );
    expect(
      (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/API/v1/system/status'),
        ),
      )).statusCode,
      404,
    );
    final swaggerCss = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8092/swagger-ui/swagger-ui.css'),
        headers: authHeaders,
      ),
    );
    expect(swaggerCss.statusCode, 200);
    expect(swaggerCss.headers['content-type'], 'text/css; charset=utf-8');
    expect(swaggerCss.headers['cache-control'], 'no-store');
    expect(swaggerCss.headers['x-content-type-options'], 'nosniff');
    final swaggerJs = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8092/swagger-ui/swagger-ui-bundle.js'),
        headers: authHeaders,
      ),
    );
    expect(swaggerJs.statusCode, 200);
    expect(
      swaggerJs.headers['content-type'],
      'application/javascript; charset=utf-8',
    );
    expect(swaggerJs.headers['cache-control'], 'no-store');
    expect(swaggerJs.headers['x-content-type-options'], 'nosniff');
    expect(
      (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/swagger-ui/secret.txt'),
          headers: authHeaders,
        ),
      )).statusCode,
      404,
    );

    // System status advertises manga mediaType & capabilities.
    final statusJson = jsonDecode(
      await (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/api/v1/system/status'),
          headers: authHeaders,
        ),
      )).readAsString(),
    ) as Map<String, Object?>;
    expect(statusJson['mediaType'], 'manga');
    expect(
      statusJson['capabilities'],
      containsAll(<String>[
        'catalog',
        'requests',
        'library',
        'hydrate',
        'releases',
      ]),
    );

    // Cover endpoint preserves strict sandbox CSP and rejects raw URLs.
    expect(
      (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'http://localhost:8092/api/v1/catalog/cover/https%3A%2F%2Fevil.example%2Fa.jpg',
          ),
          headers: authHeaders,
        ),
      )).statusCode,
      400,
    );
    final coverToken = app.coverCacheService.registerCover(
      providerId: 'anilist',
      url: 'https://$coverHost/sample.jpg',
      useRunner: false,
    );
    final okCover = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8092/api/v1/catalog/cover/$coverToken'),
        headers: authHeaders,
      ),
    );
    expect(okCover.statusCode, 200);
    expect(okCover.headers['content-type'], 'image/jpeg');
    expect(
      okCover.headers['content-security-policy'],
      "default-src 'none'; sandbox",
    );

    // Releases search sends Newznab Books/Comics categories [7000, 7030].
    final releasesResponse = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8092/api/v1/releases/search?query=RJ01234567',
        ),
        headers: authHeaders,
      ),
    );
    expect(releasesResponse.statusCode, 200);
    expect(prowlarrQueries.single.queryParametersAll['categories'], <String>[
      '7000',
      '7030',
    ]);

    // Requests create (202), status poll, idempotent cancel, and 409 on terminal.
    final createResponse = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8092/api/v1/requests'),
        headers: <String, String>{
          ...authHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{
          'providerId': 'local',
          'externalId': 'RJ01234567',
          'title': 'Test Doujin',
          'requestedBy': 'uniseerr',
        }),
      ),
    );
    expect(createResponse.statusCode, 202);
    final requestId =
        (jsonDecode(await createResponse.readAsString())
                as Map<String, Object?>)['remoteRequestId']
            as String;

    final statusPoll = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8092/api/v1/requests/status?ids=$requestId',
        ),
        headers: authHeaders,
      ),
    );
    expect(statusPoll.statusCode, 200);
    final polledItems =
        (jsonDecode(await statusPoll.readAsString())
                as Map<String, Object?>)['items']
            as List<Object?>;
    expect(polledItems, hasLength(1));

    expect(
      (await app.handler(
        shelf.Request(
          'DELETE',
          Uri.parse('http://localhost:8092/api/v1/requests/$requestId'),
          headers: authHeaders,
        ),
      )).statusCode,
      200,
    );
    // Idempotent repeat cancel returns 200.
    expect(
      (await app.handler(
        shelf.Request(
          'DELETE',
          Uri.parse('http://localhost:8092/api/v1/requests/$requestId'),
          headers: authHeaders,
        ),
      )).statusCode,
      200,
    );

    final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
    for (final terminalStatus in const <String>['completed', 'failed']) {
      final terminalId = 'req_$terminalStatus';
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: terminalId,
          providerId: 'local',
          externalId: 'RJ01234567',
          title: 'Terminal',
          requestedBy: 'uniseerr',
          status: terminalStatus,
          progressPercent: terminalStatus == 'completed' ? 100 : 0,
          stage: terminalStatus,
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      expect(
        (await app.handler(
          shelf.Request(
            'DELETE',
            Uri.parse('http://localhost:8092/api/v1/requests/$terminalId'),
            headers: authHeaders,
          ),
        )).statusCode,
        409,
      );
    }

    // Library item exposes hasComicInfo and format capabilitiesState flags.
    final libraryItemJson = jsonDecode(
      await (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/api/v1/library/RJ01234567'),
          headers: authHeaders,
        ),
      )).readAsString(),
    ) as Map<String, Object?>;
    final capabilitiesState =
        libraryItemJson['capabilitiesState'] as Map<String, Object?>;
    expect(capabilitiesState['hasComicInfo'], isTrue);
    expect(capabilitiesState['format'], 'cbz');

    // Library action: hydrate via AniList & reinject_comicinfo & rescan.
    final hydrateResponse = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8092/api/v1/library/RJ01234567/actions/hydrate',
        ),
        headers: <String, String>{
          ...authHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{'anilistId': 777}),
      ),
    );
    expect(hydrateResponse.statusCode, 200);
    final hydrateJson = jsonDecode(
      await hydrateResponse.readAsString(),
    ) as Map<String, Object?>;
    expect(hydrateJson['ok'], isTrue);
    expect(hydrateJson['message'], 'Metadata refreshed from AniList.');
    expect((hydrateJson['data'] as Map<String, Object?>)['source'], 'anilist');
    expect(await app.komgaNotifier.flushNow(), isTrue);
    expect(komgaCalls, contains('POST /api/v1/libraries/komga-lib-1/scan'));

    final reinjectResponse = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8092/api/v1/library/RJ01234567/actions/reinject_comicinfo',
        ),
        headers: <String, String>{
          ...authHeaders,
          'content-type': 'application/json',
        },
        body: '{}',
      ),
    );
    expect(reinjectResponse.statusCode, 200);

    // Non-numeric anilistId fails with 400 ValidationError.
    final badAnilistId = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8092/api/v1/library/RJ01234567/actions/hydrate',
        ),
        headers: <String, String>{
          ...authHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{'anilistId': 'not-a-number'}),
      ),
    );
    expect(badAnilistId.statusCode, 400);

    // Catalog browse/search return hasMore.
    final emptyBrowse = jsonDecode(
      await (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/api/v1/catalog/browse'),
          headers: authHeaders,
        ),
      )).readAsString(),
    ) as Map<String, Object?>;
    expect(emptyBrowse['items'], isEmpty);
    expect(emptyBrowse['hasMore'], isFalse);

    final emptySearch = jsonDecode(
      await (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/api/v1/catalog/search?query=test'),
          headers: authHeaders,
        ),
      )).readAsString(),
    ) as Map<String, Object?>;
    expect(emptySearch['items'], isEmpty);
    expect(emptySearch['hasMore'], isFalse);
  });

  test('KomgaNotifier supports HTTP Basic auth and redacts password', () async {
    String? seenAuth;
    final redactor = SecretRedactor();
    final notifier = KomgaNotifier(
      baseUrl: 'http://komga.local:25600',
      apiKey: null,
      username: 'reader',
      password: 'super-secret-komga-pass',
      libraryId: 'lib-basic',
      httpClient: MockClient((http.Request request) async {
        seenAuth = request.headers['authorization'];
        return http.Response('', 202);
      }),
      redactor: redactor,
    );
    addTearDown(notifier.dispose);

    expect(notifier.isConfigured, isTrue);
    expect(await notifier.flushNow(), isTrue);
    expect(seenAuth, startsWith('Basic '));
    expect(
      redactor.redactString('leak=$seenAuth raw=super-secret-komga-pass'),
      isNot(contains('super-secret-komga-pass')),
    );
  });

  test('disabling ANILIST_ENABLED omits provider and returns 503 for AniList calls', () async {
    final mangaDir = Directory(
      path.join(tempDir.path, 'data_no_anilist', 'media', 'manga'),
    );
    final doujinshiDir = Directory(
      path.join(tempDir.path, 'data_no_anilist', 'doujinshi'),
    );
    final sourceDir = Directory(path.join(tempDir.path, 'source_no_anilist'));
    await sourceDir.create(recursive: true);
    await File(path.join(sourceDir.path, '0001.jpg')).writeAsBytes(_jpegBytes);

    final config = InkarrConfig(
      configDir: path.join(tempDir.path, 'config_no_anilist'),
      dataDir: path.join(tempDir.path, 'data_no_anilist'),
      mangaDir: mangaDir.path,
      doujinshiDir: doujinshiDir.path,
      apiKey: 'inkarr-api-key-test',
      anilistEnabled: false,
    );
    final app = InkarrApp.create(
      config: config,
      database: InkarrDatabase.inMemory(),
    );
    addTearDown(app.close);

    await app.libraryService.packageAndRecord(
      CbzPackageRequest(
        providerId: 'local',
        externalId: 'RJ01234567',
        title: 'Test Doujin',
        isAdult: true,
        isOneshot: true,
        sourceDirectory: sourceDir,
      ),
    );

    final authHeaders = issueTestSessionHeaders(app.database);
    final statusJson = jsonDecode(
      await (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/api/v1/system/status'),
          headers: authHeaders,
        ),
      )).readAsString(),
    ) as Map<String, Object?>;
    final providerIds = (statusJson['providers'] as List<Object?>)
        .cast<Map<String, Object?>>()
        .map((provider) => provider['id'])
        .toList();
    expect(providerIds, isNot(contains('anilist')));

    for (final uri in <String>[
      'http://localhost:8092/api/v1/catalog/browse?providerId=anilist&query=test',
      'http://localhost:8092/api/v1/catalog/search?providerId=anilist&query=test',
      'http://localhost:8092/api/v1/catalog/anilist/777',
    ]) {
      expect(
        (await app.handler(
          shelf.Request('GET', Uri.parse(uri), headers: authHeaders),
        )).statusCode,
        503,
        reason: 'uri=$uri',
      );
    }

    expect(
      (await app.handler(
        shelf.Request(
          'POST',
          Uri.parse(
            'http://localhost:8092/api/v1/library/RJ01234567/actions/hydrate',
          ),
          headers: <String, String>{
            ...authHeaders,
            'content-type': 'application/json',
          },
          body: jsonEncode(const <String, Object?>{'anilistId': 777}),
        ),
      )).statusCode,
      503,
    );
  });

  test('library hydrate and reinject_comicinfo forward providerId to disambiguate shared externalIds', () async {
    final mangaDir = Directory(
      path.join(tempDir.path, 'data_provider_id', 'media', 'manga'),
    );
    final doujinshiDir = Directory(
      path.join(tempDir.path, 'data_provider_id', 'doujinshi'),
    );
    final sourceA = Directory(path.join(tempDir.path, 'src_a'));
    final sourceB = Directory(path.join(tempDir.path, 'src_b'));
    await sourceA.create(recursive: true);
    await sourceB.create(recursive: true);
    await File(path.join(sourceA.path, '0001.jpg')).writeAsBytes(_jpegBytes);
    await File(path.join(sourceB.path, '0001.jpg')).writeAsBytes(_jpegBytes);

    final db = InkarrDatabase.inMemory();
    final config = InkarrConfig(
      configDir: path.join(tempDir.path, 'config_provider_id'),
      dataDir: path.join(tempDir.path, 'data_provider_id'),
      mangaDir: mangaDir.path,
      doujinshiDir: doujinshiDir.path,
      apiKey: 'inkarr-api-key-test',
    );
    final app = InkarrApp.create(
      config: config,
      database: db,
      aniListHttpClient: MockClient((http.Request request) async {
        return http.Response(
          jsonEncode(<String, Object?>{
            'data': <String, Object?>{
              'Media': <String, Object?>{
                'id': 888,
                'isAdult': false,
                'siteUrl': 'https://anilist.co/manga/888',
                'countryOfOrigin': 'JP',
                'title': const <String, Object?>{'english': 'Targeted Hydrate'},
                'genres': const <String>['Drama'],
              },
            },
          }),
          200,
        );
      }),
    );
    addTearDown(app.close);

    final packA = await app.libraryService.packageAndRecord(
      CbzPackageRequest(
        providerId: 'provider-a',
        externalId: 'SHARED-LIB-1',
        title: 'Work A',
        isAdult: false,
        isOneshot: true,
        sourceDirectory: sourceA,
      ),
    );
    final packB = await app.libraryService.packageAndRecord(
      CbzPackageRequest(
        providerId: 'provider-b',
        externalId: 'SHARED-LIB-1',
        title: 'Work B',
        isAdult: false,
        isOneshot: true,
        sourceDirectory: sourceB,
      ),
    );
    // Ensure provider-b is strictly newer so un-scoped findByExternalId would pick B.
    db.works.upsert(
      packA.workRecord.copyWith(updatedAt: '2026-01-01T00:00:00.000000Z'),
    );
    db.works.upsert(
      packB.workRecord.copyWith(updatedAt: '2026-01-02T00:00:00.000000Z'),
    );

    final authHeaders = <String, String>{
      ...issueTestSessionHeaders(db),
      'content-type': 'application/json',
    };
    // Library item GET and actions support ?providerId= query parameter parity
    // and reject conflicting query vs body providerId values with 400.
    final getA = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8092/api/v1/library/SHARED-LIB-1?providerId=provider-a',
        ),
        headers: authHeaders,
      ),
    );
    expect(getA.statusCode, 200);
    expect(
      (jsonDecode(await getA.readAsString())
          as Map<String, Object?>)['providerId'],
      'provider-a',
    );
    expect(
      (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'http://localhost:8092/api/v1/library/SHARED-LIB-1?providerId=missing',
          ),
          headers: authHeaders,
        ),
      )).statusCode,
      404,
    );

    final conflictAction = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8092/api/v1/library/SHARED-LIB-1/actions/hydrate?providerId=provider-a',
        ),
        headers: authHeaders,
        body: jsonEncode(const <String, Object?>{
          'providerId': 'provider-b',
          'anilistId': 888,
        }),
      ),
    );
    expect(conflictAction.statusCode, 400);

    final hydrateResp = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8092/api/v1/library/SHARED-LIB-1/actions?providerId=provider-a',
        ),
        headers: authHeaders,
        body: jsonEncode(const <String, Object?>{
          'action': 'hydrate',
          'parameters': <String, Object?>{'anilistId': 888},
        }),
      ),
    );
    expect(hydrateResp.statusCode, 200);
    expect(
      db.works.findByKey('provider-a', 'SHARED-LIB-1')!.canonicalIds['anilist'],
      '888',
    );
    expect(
      db.works.findByKey('provider-b', 'SHARED-LIB-1')!.canonicalIds['anilist'],
      isNull,
    );

    final reinjectResp = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8092/api/v1/library/SHARED-LIB-1/actions/reinject_comicinfo?providerId=provider-a',
        ),
        headers: authHeaders,
        body: jsonEncode(const <String, Object?>{'providerId': 'provider-a'}),
      ),
    );
    expect(reinjectResp.statusCode, 200);
    final reinjectJson =
        jsonDecode(await reinjectResp.readAsString()) as Map<String, Object?>;
    expect(
      (reinjectJson['data'] as Map<String, Object?>)['updatedCbzFiles'],
      <String>[path.basename(packA.cbzFile.path)],
    );
    final inspectedA = await inspectCbzFile(packA.cbzFile);
    expect(inspectedA.comicInfo?.title, 'Targeted Hydrate');
    final inspectedB = await inspectCbzFile(packB.cbzFile);
    expect(inspectedB.comicInfo?.title, 'Work B');
  });

  test(
    'clamps AniList catalog limit to [1, 50] before computing hasMore',
    () async {
      final requestedLimits = <int>[];
      final app = InkarrApp.create(
        config: InkarrConfig(
          configDir: path.join(tempDir.path, 'config_limit'),
          dataDir: path.join(tempDir.path, 'data_limit'),
          mangaDir: path.join(tempDir.path, 'data_limit', 'media', 'manga'),
          doujinshiDir: path.join(tempDir.path, 'data_limit', 'doujinshi'),
          apiKey: 'inkarr-api-key-test',
        ),
        database: InkarrDatabase.inMemory(clock: () => fixedTestUtcNow),
        clock: () => fixedTestUtcNow,
        aniListHttpClient: MockClient((http.Request request) async {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          final variables = body['variables'] as Map<String, Object?>;
          final perPage = variables['perPage'] as int;
          requestedLimits.add(perPage);
          final media = List<Map<String, Object?>>.generate(
            perPage,
            (index) => <String, Object?>{
              'id': 1000 + index,
              'isAdult': false,
              'siteUrl': 'https://anilist.co/manga/${1000 + index}',
              'countryOfOrigin': 'JP',
              'title': <String, Object?>{'english': 'Manga ${index + 1}'},
            },
          );
          return http.Response(
            jsonEncode(<String, Object?>{
              'data': <String, Object?>{
                'Page': <String, Object?>{'media': media},
              },
            }),
            200,
          );
        }),
      );
      addTearDown(app.close);

      final authHeaders = issueTestSessionHeaders(app.database);
      final zeroLimit = jsonDecode(
        await (await app.handler(
          shelf.Request(
            'GET',
            Uri.parse(
              'http://localhost:8092/api/v1/catalog/search?providerId=anilist&query=test&limit=0',
            ),
            headers: authHeaders,
          ),
        )).readAsString(),
      ) as Map<String, Object?>;
      expect(requestedLimits.last, 1);
      expect(zeroLimit['items'], hasLength(1));
      expect(zeroLimit['hasMore'], isTrue);

      final overLimit = jsonDecode(
        await (await app.handler(
          shelf.Request(
            'GET',
            Uri.parse(
              'http://localhost:8092/api/v1/catalog/browse?providerId=anilist&query=test&limit=100',
            ),
            headers: authHeaders,
          ),
        )).readAsString(),
      ) as Map<String, Object?>;
      expect(requestedLimits.last, 50);
      expect(overLimit['items'], hasLength(50));
      expect(overLimit['hasMore'], isTrue);
    },
  );

  test('omits limit on extension catalog browse/search RPC when query param omitted', () async {
    final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
    final extDir = Directory(
      path.join(tempDir.path, 'config_ext_nolimit', 'extensions'),
    );
    await extDir.create(recursive: true);
    final artifactFile = File(path.join(extDir.path, 'cat-ext.aix'));
    await artifactFile.writeAsBytes(const <int>[1, 2, 3]);
    // SHA-256 of [1, 2, 3].
    const sha =
        '039058c6f2c0cb492c533b0a4d14ef77cc0f78abccced5287d84a1a2011cfb81';
    db.extensions.upsertDiscoveredExtension(
      repoId: 'repo-nolimit',
      entry: const DiscoveredExtensionInput(
        id: 'cat-ext',
        ecosystem: ExtensionEcosystem.aidoku,
        name: 'Catalog Ext',
        version: '1.0.0',
        downloadUrl: 'https://repo.example.com/cat.aix',
        sha256: sha,
        languages: <String>['en'],
        contentRating: 'safe',
      ),
    );
    db.extensions.setInstalledArtifact(
      id: 'cat-ext',
      artifactPath: artifactFile.path,
    );
    db.extensions.approveExtension('cat-ext', sha);

    final rpcBodies = <String, Map<String, Object?>>{};
    final app = InkarrApp.create(
      config: InkarrConfig(
        configDir: path.join(tempDir.path, 'config_ext_nolimit'),
        dataDir: path.join(tempDir.path, 'data_ext_nolimit'),
        mangaDir: path.join(tempDir.path, 'data_ext_nolimit', 'media', 'manga'),
        doujinshiDir: path.join(tempDir.path, 'data_ext_nolimit', 'doujinshi'),
        apiKey: 'inkarr-api-key-test',
        runnerUrl: 'http://runner.internal:8093',
        runnerToken: 'runner-secret',
      ),
      database: db,
      clock: () => fixedTestUtcNow,
      runnerHttpClient: MockClient((http.Request request) async {
        if (request.url.path == '/rpc/v1/artifacts/stage') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'stagedId': 'st-nolimit',
              'sha256': sha,
              'sizeBytes': 3,
            }),
            200,
          );
        }
        if (request.url.path == '/rpc/v1/sessions/browse' ||
            request.url.path == '/rpc/v1/sessions/search') {
          rpcBodies[request.url.path] =
              jsonDecode(request.body) as Map<String, Object?>;
          final items = List<Map<String, Object?>>.generate(
            30,
            (index) => <String, Object?>{
              'providerId': 'cat-ext',
              'externalId': 'item-${index + 1}',
              'title': 'Item ${index + 1}',
              'creators': const <String>[],
              'tags': const <String>[],
              'contentRating': 'safe',
              'metrics': const <String, Object?>{},
            },
          );
          return http.Response(
            jsonEncode(<String, Object?>{'items': items, 'hasMore': false}),
            200,
          );
        }
        return http.Response('unexpected', 404);
      }),
    );
    addTearDown(app.close);

    final authHeaders = issueTestSessionHeaders(db);
    final browseResponse = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8092/api/v1/catalog/browse?providerId=cat-ext',
        ),
        headers: authHeaders,
      ),
    );
    expect(browseResponse.statusCode, 200);
    final browseJson =
        jsonDecode(await browseResponse.readAsString()) as Map<String, Object?>;
    expect(rpcBodies['/rpc/v1/sessions/browse']!.containsKey('limit'), false);
    expect(browseJson['items'], hasLength(30));
    expect(browseJson['hasMore'], isFalse);

    final searchResponse = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8092/api/v1/catalog/search?providerId=cat-ext&query=test',
        ),
        headers: authHeaders,
      ),
    );
    expect(searchResponse.statusCode, 200);
    final searchJson =
        jsonDecode(await searchResponse.readAsString()) as Map<String, Object?>;
    expect(rpcBodies['/rpc/v1/sessions/search']!.containsKey('limit'), false);
    expect(searchJson['items'], hasLength(30));
    expect(searchJson['hasMore'], isFalse);
  });

  test('library API returns coverUrl and serves folder, nested CBZ, and 404 covers safely', () async {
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
    final configDir = path.join(tempDir.path, 'config_lib_cover');
    final dataDir = Directory(path.join(tempDir.path, 'data_lib_cover'));
    final mangaDir = Directory(path.join(dataDir.path, 'media', 'manga'));
    final doujinshiDir = Directory(path.join(dataDir.path, 'doujinshi'));
    final nestedSeriesDir = Directory(
      path.join(mangaDir.path, 'mangas', 'Source (EN)', 'Nested Series'),
    );
    final folderCoverDir = Directory(
      path.join(mangaDir.path, 'Folder Cover Series'),
    );
    final symlinkDir = Directory(path.join(mangaDir.path, 'Symlink Series'));
    final emptyDir = Directory(path.join(mangaDir.path, 'Empty Corrupt'));
    await nestedSeriesDir.create(recursive: true);
    await folderCoverDir.create(recursive: true);
    await symlinkDir.create(recursive: true);
    await emptyDir.create(recursive: true);
    await doujinshiDir.create(recursive: true);

    final cbzBytes = ZipEncoder().encodeBytes(
      Archive()..addFile(ArchiveFile.bytes('0001.jpg', _jpegBytes)),
    );
    await File(path.join(nestedSeriesDir.path, 'Chapter 01.cbz'))
        .writeAsBytes(cbzBytes);
    await File(path.join(folderCoverDir.path, 'Chapter 01.cbz'))
        .writeAsBytes(cbzBytes);
    await File(path.join(folderCoverDir.path, 'cover.png'))
        .writeAsBytes(pngBytes);
    await File(path.join(symlinkDir.path, 'Chapter 01.cbz'))
        .writeAsBytes(cbzBytes);
    final outsideCover = File(path.join(tempDir.path, 'outside_cover.png'));
    await outsideCover.writeAsBytes(pngBytes);
    try {
      await Link(path.join(symlinkDir.path, 'cover.png'))
          .create(outsideCover.path);
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode != 1314) {
        rethrow;
      }
    }
    final corruptCbz = File(path.join(emptyDir.path, 'bad.cbz'));
    await corruptCbz.writeAsBytes(utf8.encode('not a zip'));

    final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
    final nowIso = formatSqliteUtcTimestamp(fixedTestUtcNow);
    db.works
      ..upsert(
        MangaWorkRecord(
          externalId: 'Nested Series (EN)',
          providerId: 'local',
          canonicalIds: const <String, String>{},
          title: 'Nested Series (EN)',
          authors: const <String>[],
          artists: const <String>[],
          tags: const <String>[],
          isAdult: false,
          relativePath: 'manga/mangas',
          pageCount: 1,
          chapterCount: 1,
          updatedAt: nowIso,
        ),
      )
      ..upsert(
        MangaWorkRecord(
          externalId: 'Folder Cover Series',
          providerId: 'local',
          canonicalIds: const <String, String>{},
          title: 'Folder Cover Series',
          authors: const <String>[],
          artists: const <String>[],
          tags: const <String>[],
          isAdult: false,
          relativePath: 'manga/Folder Cover Series',
          pageCount: 1,
          chapterCount: 1,
          updatedAt: nowIso,
        ),
      )
      ..upsert(
        MangaWorkRecord(
          externalId: 'Symlink Series',
          providerId: 'local',
          canonicalIds: const <String, String>{},
          title: 'Symlink Series',
          authors: const <String>[],
          artists: const <String>[],
          tags: const <String>[],
          isAdult: false,
          relativePath: 'manga/Symlink Series',
          pageCount: 1,
          chapterCount: 1,
          updatedAt: nowIso,
        ),
      )
      ..upsert(
        MangaWorkRecord(
          externalId: 'Empty Corrupt',
          providerId: 'local',
          canonicalIds: const <String, String>{},
          title: 'Empty Corrupt',
          authors: const <String>[],
          artists: const <String>[],
          tags: const <String>[],
          isAdult: false,
          relativePath: 'manga/Empty Corrupt',
          pageCount: 0,
          chapterCount: 1,
          updatedAt: nowIso,
        ),
      );

    final app = InkarrApp.create(
      config: InkarrConfig(
        configDir: configDir,
        dataDir: dataDir.path,
        mangaDir: mangaDir.path,
        doujinshiDir: doujinshiDir.path,
        apiKey: 'inkarr-api-key-test',
      ),
      database: db,
      clock: () => fixedTestUtcNow,
    );
    addTearDown(app.close);

    final authHeaders = issueTestSessionHeaders(db);
    final listResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8092/api/v1/library'),
        headers: authHeaders,
      ),
    );
    expect(listResp.statusCode, 200);
    final listJson =
        jsonDecode(await listResp.readAsString()) as Map<String, Object?>;
    final items = (listJson['items'] as List<Object?>)
        .cast<Map<String, Object?>>();
    final nestedItem = items.firstWhere(
      (item) => item['externalId'] == 'Nested Series (EN)',
    );
    expect(
      nestedItem['coverUrl'],
      '/api/v1/library/${Uri.encodeComponent('Nested Series (EN)')}/cover?providerId=local',
    );

    // 1. Nested subdirectory CBZ page 1 extraction with spaces in externalId.
    final nestedCoverResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8092${nestedItem['coverUrl']}'),
        headers: authHeaders,
      ),
    );
    expect(nestedCoverResp.statusCode, 200);
    expect(nestedCoverResp.headers['content-type'], 'image/jpeg');
    expect(nestedCoverResp.headers['x-content-type-options'], 'nosniff');
    expect(
      nestedCoverResp.headers['content-security-policy'],
      sandboxAssetContentSecurityPolicy,
    );
    expect(await nestedCoverResp.read().expand((c) => c).toList(), _jpegBytes);

    // 2. Direct-child cover.png preferred over CBZ page 1.
    final folderCoverResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8092/api/v1/library/Folder%20Cover%20Series/cover?providerId=local',
        ),
        headers: authHeaders,
      ),
    );
    expect(folderCoverResp.statusCode, 200);
    expect(folderCoverResp.headers['content-type'], 'image/png');
    expect(await folderCoverResp.read().expand((c) => c).toList(), pngBytes);

    // 3. Symlinked folder cover.png is ignored, falling back to CBZ JPEG page 1.
    final symlinkCoverResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8092/api/v1/library/Symlink%20Series/cover?providerId=local',
        ),
        headers: authHeaders,
      ),
    );
    expect(symlinkCoverResp.statusCode, 200);
    expect(symlinkCoverResp.headers['content-type'], 'image/jpeg');

    // 4. Corrupt/missing cover returns 404.
    final missingCoverResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8092/api/v1/library/Empty%20Corrupt/cover?providerId=local',
        ),
        headers: authHeaders,
      ),
    );
    expect(missingCoverResp.statusCode, 404);
  });

  test('enforces X-Api-Key Fulfillment allowlist, denies releaseOverride, and redacts KeigoSub config', () async {
    final redactor = SecretRedactor();
    final config = InkarrConfig.fromEnvironment(<String, String>{
      'CONFIG_DIR': path.join(tempDir.path, 'scope_config'),
      'DATA_DIR': path.join(tempDir.path, 'scope_data'),
      'MANGA_DIR': path.join(tempDir.path, 'scope_data', 'manga'),
      'DOUJINSHI_DIR': path.join(tempDir.path, 'scope_data', 'doujinshi'),
      'API_KEY': 'inkarr-machine-key',
      'KEIGOSUB_URL': 'http://keigosub.local:8080',
      'KEIGOSUB_API_KEY': 'inkarr-keigosub-secret',
    });
    final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
    final app = InkarrApp.create(
      config: config,
      database: db,
      redactor: redactor,
      clock: () => fixedTestUtcNow,
    );
    addTearDown(app.close);

    expect(
      redactor.redactString('leak=inkarr-keigosub-secret'),
      isNot(contains('inkarr-keigosub-secret')),
    );

    const apiKeyHeaders = <String, String>{'x-api-key': 'inkarr-machine-key'};
    final sessionHeaders = issueTestSessionHeaders(db);

    // Non-allowlisted routes return 403 api_key_scope_denied for X-Api-Key.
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
          Uri.parse('http://localhost:8092$route'),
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

    // Session auth still accesses /api/v1/system/summary with redacted KeigoSub fields.
    final summaryResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8092/api/v1/system/summary'),
        headers: sessionHeaders,
      ),
    );
    expect(summaryResp.statusCode, 200);
    final summaryBody = await summaryResp.readAsString();
    expect(summaryBody, isNot(contains('inkarr-keigosub-secret')));
    final summaryJson = jsonDecode(summaryBody) as Map<String, Object?>;
    expect(summaryJson['keigosubUrl'], 'http://keigosub.local:8080');
    expect(summaryJson['keigosubApiKeyConfigured'], isTrue);

    // X-Api-Key may read /api/v1/system/status (advertising subtitles).
    final statusResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8092/api/v1/system/status'),
        headers: apiKeyHeaders,
      ),
    );
    expect(statusResp.statusCode, 200);
    final statusJson =
        jsonDecode(await statusResp.readAsString()) as Map<String, Object?>;
    expect(statusJson['capabilities'], contains('subtitles'));

    // X-Api-Key may NOT send releaseOverride.
    final overrideResp = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8092/api/v1/requests'),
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

    // X-Api-Key may create, list, poll status, DELETE, and POST cancel requests.
    final create1 = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8092/api/v1/requests'),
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
          Uri.parse('http://localhost:8092/api/v1/requests?ids=$reqId1'),
          headers: apiKeyHeaders,
        ),
      )).statusCode,
      200,
    );
    expect(
      (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/api/v1/requests/status?ids=$reqId1'),
          headers: apiKeyHeaders,
        ),
      )).statusCode,
      200,
    );
    expect(
      (await app.handler(
        shelf.Request(
          'DELETE',
          Uri.parse('http://localhost:8092/api/v1/requests/$reqId1'),
          headers: apiKeyHeaders,
        ),
      )).statusCode,
      200,
    );

    final create2 = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8092/api/v1/requests'),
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
          Uri.parse('http://localhost:8092/api/v1/requests/$reqId2/cancel'),
          headers: <String, String>{
            ...apiKeyHeaders,
            'content-type': 'application/json',
          },
          body: '{}',
        ),
      )).statusCode,
      200,
    );
  });

  test(
    'catalog browse and search preserve nextCursor and warnings from runner',
    () async {
      final db = InkarrDatabase.inMemory();
      final configDirPath = path.join(tempDir.path, 'config_cursor');
      final extDir = Directory(path.join(configDirPath, 'extensions'));
      await extDir.create(recursive: true);
      final extFile = File(path.join(extDir.path, 'cursor.aix'));
      final extBytes = utf8.encode('cursor-ext');
      await extFile.writeAsBytes(extBytes);
      final sha = sha256Hex('cursor-ext');
      db.extensions.upsertRepository(
        ExtensionRepository(
          id: 'repo-cursor',
          name: 'Cursor Repo',
          ecosystem: ExtensionEcosystem.aidoku,
          indexUrl: 'https://repo.example.com/cursor/index.json',
          enabled: true,
          createdAt: formatSqliteUtcTimestamp(fixedTestUtcNow),
        ),
      );
      db.extensions.upsertDiscoveredExtension(
        repoId: 'repo-cursor',
        entry: DiscoveredExtensionInput(
          id: 'cursor-ext',
          ecosystem: ExtensionEcosystem.aidoku,
          name: 'Cursor Ext',
          version: '1.0.0',
          downloadUrl: 'https://repo.example.com/cursor.aix',
          sha256: sha,
          languages: const <String>['en'],
          contentRating: 'safe',
          allowedHosts: const <String>['manga.example.com'],
        ),
      );
      db.extensions.setInstalledArtifact(
        id: 'cursor-ext',
        artifactPath: extFile.path,
        sha256: sha,
      );
      db.extensions.approveExtension('cursor-ext', sha);

      final app = InkarrApp.create(
        config: InkarrConfig(
          configDir: configDirPath,
          dataDir: path.join(tempDir.path, 'data_cursor'),
          mangaDir: path.join(tempDir.path, 'data_cursor', 'media', 'manga'),
          doujinshiDir: path.join(tempDir.path, 'data_cursor', 'doujinshi'),
          apiKey: 'inkarr-api-key-test',
          runnerUrl: 'http://runner.internal:8093',
          runnerToken: 'runner-secret',
        ),
        database: db,
        runnerHttpClient: MockClient((http.Request request) async {
          if (request.url.path == '/rpc/v1/artifacts/stage') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'stagedId': 'staged-cursor',
                'sha256': sha,
                'sizeBytes': extBytes.length,
              }),
              200,
            );
          }
          if (request.url.path == '/rpc/v1/sessions/browse' ||
              request.url.path == '/rpc/v1/sessions/search') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'items': <Map<String, Object?>>[
                  <String, Object?>{
                    'providerId': 'cursor-ext',
                    'externalId': 'm-1',
                    'title': 'Manga One',
                    'creators': const <String>[],
                    'tags': const <String>[],
                    'contentRating': 'safe',
                    'metrics': const <String, Object?>{},
                  },
                ],
                'hasMore': true,
                'nextCursor': 'next-abc',
                'warnings': const <String>['partial upstream timeout'],
              }),
              200,
            );
          }
          return http.Response('unexpected', 404);
        }),
      );
      addTearDown(app.close);

      final authHeaders = issueTestSessionHeaders(db);
      for (final endpoint in const <String>[
        '/api/v1/catalog/browse?providerId=cursor-ext',
        '/api/v1/catalog/search?providerId=cursor-ext&query=manga',
      ]) {
        final response = await app.handler(
          shelf.Request(
            'GET',
            Uri.parse('http://localhost:8092$endpoint'),
            headers: authHeaders,
          ),
        );
        expect(response.statusCode, 200);
        final json =
            jsonDecode(await response.readAsString()) as Map<String, Object?>;
        expect(json['nextCursor'], 'next-abc');
        expect(json['warnings'], const <String>['partial upstream timeout']);
      }
    },
  );

  test('AniListClient and InkarrApp forward injected ProviderPool', () async {
    final closedPool = ProviderPool()..close();
    final client = AniListClient(
      httpClient: MockClient((_) async => http.Response('{}', 200)),
      providerPool: closedPool,
    );
    addTearDown(client.close);

    await expectLater(
      client.searchManga(query: 'test'),
      throwsA(isA<StateError>()),
    );

    final db = InkarrDatabase.inMemory();
    final app = InkarrApp.create(
      config: InkarrConfig(
        configDir: path.join(tempDir.path, 'pool_cfg'),
        dataDir: path.join(tempDir.path, 'pool_data'),
        mangaDir: path.join(tempDir.path, 'pool_data', 'media', 'manga'),
        doujinshiDir: path.join(tempDir.path, 'pool_data', 'doujinshi'),
        apiKey: 'inkarr-api-key-test',
      ),
      database: db,
      providerPool: closedPool,
      aniListHttpClient: MockClient((_) async => http.Response('{}', 200)),
    );
    addTearDown(app.close);

    await expectLater(
      app.aniListClient.searchManga(query: 'test'),
      throwsA(isA<StateError>()),
    );
  });

  test('InkarrApp.create rolls back owned resources without closing caller DB or pool', () async {
    final callerDb = InkarrDatabase.inMemory();
    addTearDown(callerDb.close);
    final callerPool = ProviderPool();
    addTearDown(callerPool.close);

    expect(
      () => InkarrApp.create(
        config: InkarrConfig(
          configDir: path.join(tempDir.path, 'fail_cfg'),
          dataDir: path.join(tempDir.path, 'fail_data'),
          mangaDir: path.join(tempDir.path, 'fail_data', 'media', 'manga'),
          doujinshiDir: path.join(tempDir.path, 'fail_data', 'doujinshi'),
          apiKey: 'inkarr-api-key-test',
          prowlarrUrl: 'ftp://invalid.example',
          prowlarrApiKey: 'key',
        ),
        database: callerDb,
        providerPool: callerPool,
      ),
      throwsA(isA<ArgumentError>()),
    );
    expect(callerPool.isClosed, isFalse);
    expect(callerDb.manager.database.select('SELECT 1 AS ok').single['ok'], 1);

    final ownedConfigDir = path.join(tempDir.path, 'owned_fail_cfg');
    final ownedConfig = InkarrConfig(
      configDir: ownedConfigDir,
      dataDir: path.join(tempDir.path, 'owned_fail_data'),
      mangaDir: path.join(tempDir.path, 'owned_fail_data', 'media', 'manga'),
      doujinshiDir: path.join(tempDir.path, 'owned_fail_data', 'doujinshi'),
      apiKey: 'inkarr-api-key-test',
      prowlarrUrl: 'ftp://invalid.example',
      prowlarrApiKey: 'key',
    );
    expect(
      () => InkarrApp.create(config: ownedConfig),
      throwsA(isA<ArgumentError>()),
    );
    final dbFile = File(ownedConfig.databasePath);
    expect(dbFile.existsSync(), isTrue);
    // Confirm SQLite handle was closed cleanly (deletable on Windows).
    dbFile.deleteSync();
    expect(dbFile.existsSync(), isFalse);
  });

  test('getLibraryCover rejects oversized folder cover and serves cover within maxCoverBytes', () async {
    final mangaDir = Directory(
      path.join(tempDir.path, 'cover_data', 'media', 'manga'),
    );
    final doujinshiDir = Directory(
      path.join(tempDir.path, 'cover_data', 'doujinshi'),
    );
    final workDir = Directory(path.join(mangaDir.path, 'Bounded Work'));
    await workDir.create(recursive: true);

    final db = InkarrDatabase.inMemory();
    final app = InkarrApp.create(
      config: InkarrConfig(
        configDir: path.join(tempDir.path, 'cover_cfg'),
        dataDir: path.join(tempDir.path, 'cover_data'),
        mangaDir: mangaDir.path,
        doujinshiDir: doujinshiDir.path,
        apiKey: 'inkarr-api-key-test',
      ),
      database: db,
    );
    addTearDown(app.close);

    db.works.upsert(
      const MangaWorkRecord(
        externalId: 'bounded-1',
        providerId: 'local',
        canonicalIds: <String, String>{},
        title: 'Bounded Work',
        authors: <String>[],
        artists: <String>[],
        tags: <String>[],
        isAdult: false,
        relativePath: 'manga/Bounded Work',
        pageCount: 0,
        chapterCount: 0,
        updatedAt: '2026-12-01T00:00:00.000Z',
      ),
    );

    final smallCache = CoverCacheService(
      coversDirectory: Directory(path.join(tempDir.path, 'small_covers')),
      fetchRunnerMedia: (_) async => throw StateError('unexpected'),
      maxCoverBytes: 12,
    );
    addTearDown(smallCache.close);

    final service = FulfillmentService(
      database: db,
      extensionService: app.extensionService,
      runnerClient: app.runnerClient,
      aniListClient: app.aniListClient,
      coverCacheService: smallCache,
      prowlarrClient: app.prowlarrClient,
      libraryService: app.libraryService,
      metadataHydrator: app.metadataHydrator,
      webhookDispatcher: app.webhookDispatcher,
    );

    final coverFile = File(path.join(workDir.path, 'cover.jpg'));
    final oversizedBytes = <int>[..._jpegBytes, ...List<int>.filled(8, 0)];
    await coverFile.writeAsBytes(oversizedBytes);
    await expectLater(
      service.getLibraryCover('bounded-1', providerId: 'local'),
      throwsA(isA<NotFoundError>()),
    );

    final exactBytes = <int>[..._jpegBytes, ...List<int>.filled(4, 0)];
    await coverFile.writeAsBytes(exactBytes);
    final served = await service.getLibraryCover(
      'bounded-1',
      providerId: 'local',
    );
    expect(served.bytes, exactBytes);
  });
}
