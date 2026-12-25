import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr/uniseerr.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

final Uint8List _samplePng = Uint8List.fromList(const <int>[
  0x89,
  0x50,
  0x4e,
  0x47,
  0x0d,
  0x0a,
  0x1a,
  0x0a,
  0x00,
  0x00,
  0x00,
  0x0d,
  0x49,
  0x48,
  0x44,
  0x52,
  0x00,
  0x00,
  0x00,
  0x01,
  0x00,
  0x00,
  0x00,
  0x01,
  0x08,
  0x06,
  0x00,
  0x00,
  0x00,
  0x1f,
  0x15,
  0xc4,
  0x89,
]);

Future<MockClient> purchaseFixture(String name) async {
  final responses =
      jsonDecode(await File('test/fixtures/$name.json').readAsString()) as Map;
  return MockClient((request) async {
    final response = responses[request.url.path];
    return response == null
        ? http.Response('not found', 404)
        : http.Response(jsonEncode(response), 200);
  });
}

const String _syntheticRetailJs = r'''
// @ts-check
function* provider(operation, input) {
  if (operation === 'manifest') {
    return {
      apps: ['uniseerr', 'inkarr', 'phonarr'],
      name: 'Retail Fixture',
      cookieDomain: 'dlsite.com',
      loginOrigin: 'https://login.dlsite.com',
      hosts: ['dlsite.com', 'play.dlsite.com', 'login.dlsite.com'],
      covers: ['img.dlsite.jp', 'media.dlsite.com'],
      media: ['manga', 'audio', 'anime'],
      capabilities: ['identify', 'browse', 'search', 'detail', 'purchases', 'login'],
    };
  }
  if (operation === 'identify') {
    const match = /\b[RBV]J\d{6,8}\b/.exec(String(input.name || '').toUpperCase());
    return { externalId: match ? match[0] : null };
  }
  if (operation === 'purchases') {
    const salesRes = yield { url: 'https://play.dlsite.com/api/v3/content/sales?last=0' };
    const sales = JSON.parse(salesRes.body);
    const worksRes = yield {
      url: 'https://play.dlsite.com/api/v3/content/works',
      body: JSON.stringify((sales.works || []).map((w) => w.workno)),
    };
    const works = JSON.parse(worksRes.body).works || [];
    return {
      items: works.map((w) => ({
        externalId: w.workno,
        title: (w.name && (w.name.en_US || w.name.ja_JP)) || w.workno,
        circle: (w.maker && w.maker.name && (w.maker.name.en_US || w.maker.name.ja_JP)) || null,
        mediaType: w.work_type === 'SOU' ? 'audio' : 'manga',
        isAdult: w.site_id !== 'home',
        coverUrl: w.work_files && w.work_files.main ? w.work_files.main : null,
      })),
    };
  }
  if (operation === 'login') {
    if (input.challenge) {
      const challenge = input.challenge;
      const res = yield {
        url: challenge.url,
        form: challenge.form,
        referer: challenge.url,
        secrets: { code: challenge.field },
      };
      return { verified: res.status === 200 || res.status === 302 };
    }
    const start = yield { url: 'https://login.dlsite.com/login?user=self' };
    const tokenMatch = /name="_token"[^>]*value="([^"]+)"/.exec(start.body);
    const page = yield {
      url: 'https://login.dlsite.com/login',
      form: { _token: tokenMatch ? tokenMatch[1] : '' },
      referer: 'https://login.dlsite.com/login',
      secrets: { username: 'login_id', password: 'password' },
    };
    if (/autocomplete="one-time-code"/.exec(page.body)) {
      const actionMatch = /action="([^"]+)"/.exec(page.body);
      const nextToken = /name="_token"[^>]*value="([^"]+)"/.exec(page.body);
      const target = actionMatch ? actionMatch[1] : '/code';
      return {
        challenge: {
          url: target.startsWith('http') ? target : 'https://login.dlsite.com' + target,
          form: { _token: nextToken ? nextToken[1] : '' },
          field: 'code',
        },
      };
    }
    const sales = yield { url: 'https://play.dlsite.com/api/v3/content/sales?last=0' };
    return { verified: sales.status === 200 };
  }
  return { items: [] };
}
''';

Future<void> main() async {
  final realProvidersDir = await ProviderExtension.directory();
  final fixtureProvidersDir = await Directory.systemTemp.createTemp(
    'uniseerr_portal_providers_',
  );
  await for (final entity in realProvidersDir.list(followLinks: false)) {
    if (entity is File && entity.uri.pathSegments.last.endsWith('.js')) {
      final name = entity.uri.pathSegments.last;
      await entity.copy(fixtureProvidersDir.uri.resolve(name).toFilePath());
    }
  }
  await File.fromUri(fixtureProvidersDir.uri.resolve('dlsite.js'))
      .writeAsString(_syntheticRetailJs);
  ProviderExtension.setDirectoryOverride(fixtureProvidersDir);
  tearDownAll(() async {
    ProviderExtension.setDirectoryOverride(null);
    if (await fixtureProvidersDir.exists()) {
      await fixtureProvidersDir.delete(recursive: true);
    }
  });

  final store = (await ProviderExtension.stores()).entries.single;
  final coverHost = (store.value['covers']! as List).first as String;
  final cookieDomain = store.value['cookieDomain']! as String;

  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('uniseerr_portal_test_');
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  if (store.value['localSession'] == true) {
    test(
      'portal-only login rejects imports and keeps earlier sessions isolated',
      () async {
        final app = UniseerrApp.create(
          config: UniseerrConfig(configDir: tempDir.path),
          database: UniseerrDatabase.inMemory(),
        );
        addTearDown(app.close);
        final service = app.providerService;
        final saved = service.sessions.store(1, store.key);
        await saved.save([
          ProviderCookie(
            name: 'sid',
            value: 'test-cookie',
            domain: cookieDomain,
          ),
        ]);
        final status = await service.getSessionStatus(
          1,
          store.key,
          allowAdult: false,
        );
        expect(status['saved'], isTrue);
        expect(status['connected'], isFalse);
        expect(jsonEncode(status), isNot(contains('test-cookie')));
        await expectLater(
          service.signIn(1, store.key, {
            'username': 'fixture',
            'password': '  ',
          }, allowAdult: false),
          throwsA(isA<ValidationError>()),
        );
        await expectLater(
          service.saveAndSyncSession(
            userId: 1,
            providerId: store.key,
            rawCookieInput: 'sid=changed',
            allowAdult: false,
          ),
          throwsA(isA<ServiceUnavailableError>()),
        );
        expect((await saved.load()).single.value, 'test-cookie');
        await service.clearAndRevokeSession(1, store.key);
        expect(await saved.load(), isEmpty);
      },
    );
  }

  test('provider challenges are user-bound, single use and preserve the prior session on rejection', () async {
    var blocked = false;
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path),
      database: UniseerrDatabase.inMemory(),
      providerHttpClient: MockClient((request) async {
        if (blocked) {
          return http.Response('', 403, headers: {'cf-mitigated': 'challenge'});
        }
        if (request.method == 'GET') {
          return http.Response(
            '<form><input name="_token" type="hidden" value="first"><input name="password"></form>',
            200,
          );
        }
        if (request.url.path == '/code') return http.Response('', 403);
        return http.Response(
          '<form action="/code"><input name="_token" type="hidden" value="second"><input name="code" autocomplete="one-time-code"></form>',
          200,
        );
      }),
    );
    addTearDown(app.close);
    final service = app.providerService;
    await service.sessions.save(1, store.key, 'sid=original');
    final credentials = {'username': 'sample', 'password': 'test-only'};
    final start = await service.signIn(
      1,
      store.key,
      credentials,
      allowAdult: false,
    );
    expect(start.keys, ['challenge']);
    final body = {...start, 'code': '012345'};
    for (final user in [2, 1, 1]) {
      await expectLater(
        service.signIn(user, store.key, body, allowAdult: false),
        throwsA(isA<ValidationError>()),
      );
    }
    blocked = true;
    await expectLater(
      service.signIn(1, store.key, credentials, allowAdult: false),
      throwsA(
        isA<ForbiddenError>().having(
          (e) => e.code,
          'code',
          'provider_browser_required',
        ),
      ),
    );
    expect(
      (await service.sessions.store(1, store.key).load()).single.value,
      'original',
    );
  });

  test(
    'disconnect invalidates a login that is still awaiting verification',
    () async {
      final started = Completer<void>();
      final resume = Completer<void>();
      final app = UniseerrApp.create(
        config: UniseerrConfig(configDir: tempDir.path),
        database: UniseerrDatabase.inMemory(),
        providerHttpClient: MockClient((request) async {
          if (request.url.query == 'user=self') {
            return http.Response(
              '<form><input type="hidden" name="_token" value="csrf"><input name="password"></form>',
              200,
            );
          }
          if (request.method == 'POST') {
            started.complete();
            await resume.future;
            return http.Response(
              'ok',
              200,
              headers: {
                'set-cookie': 'sid=access; Domain=$cookieDomain; Path=/',
              },
            );
          }
          return http.Response('[]', 200);
        }),
      );
      addTearDown(app.close);
      final service = app.providerService;
      final pending = service.signIn(1, store.key, {
        'username': 'sample',
        'password': 'sample',
      }, allowAdult: false);
      await started.future;
      await service.clearAndRevokeSession(1, store.key);
      resume.complete();
      await expectLater(pending, throwsA(isA<ConflictError>()));
      expect(await service.sessions.store(1, store.key).load(), isEmpty);
    },
  );

  test(
    'OpenAPI 3.1 route coverage matches every registered route in UniseerrApp',
    () {
      final app = UniseerrApp.create(
        config: UniseerrConfig(configDir: tempDir.path),
        database: UniseerrDatabase.inMemory(),
      );
      addTearDown(app.close);

      final specYaml = File('docs/api/openapi.yaml').readAsStringSync();
      final report = verifyOpenApiRouteCoverage(
        openApiYamlOrJson: specYaml,
        registeredRoutes: app.routeRegistry.routes,
      );
      expect(report.missingInSpec, isEmpty);
      expect(report.extraInSpec, isEmpty);
      expect(report.untaggedOperations, isEmpty);
      expect(report.isValid, isTrue);
    },
  );

  test('Instance-bound HMAC webhook blocks cross-instance spoofing (403), expired timestamp (401), and invalid signature (401)', () async {
    final now = DateTime.utc(2026, 12, 23, 21, 0);
    final database = UniseerrDatabase.inMemory();
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path),
      database: database,
      clock: () => now,
    );
    addTearDown(app.close);

    database
      ..createInstance(
        id: 'inkarr-a',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr A',
        baseUrl: 'http://inkarr-a:8080',
        apiKey: 'key-a',
        webhookSecret: 'secret-a',
      )
      ..createInstance(
        id: 'inkarr-b',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr B',
        baseUrl: 'http://inkarr-b:8080',
        apiKey: 'key-b',
        webhookSecret: 'secret-b',
      );

    final requestRow = database.createMediaRequest(
      mediaId: CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: store.key,
        externalId: 'RJ111111',
      ),
      title: 'Test Manga',
      isAdult: false,
      status: RequestStatus.submitted,
      fulfillmentInstanceId: 'inkarr-a',
      remoteRequestId: 'remote-1',
    );

    final freshTimestamp = '${now.millisecondsSinceEpoch ~/ 1000}';
    final staleTimestamp = '${(now.millisecondsSinceEpoch ~/ 1000) - 360}';

    // 1. Valid HMAC from Instance B trying to update Instance A's request -> 403!
    final spoofBody = utf8.encode(
      jsonEncode(<String, Object?>{
        'instanceId': 'inkarr-b',
        'remoteRequestId': 'remote-1',
        'uniseerrRequestId': requestRow.id,
        'status': 'available',
        'progressPercent': 100.0,
        'stage': 'completed',
        'isAdult': false,
      }),
    );
    final spoofSig = HmacWebhookSigner.sign(
      secret: 'secret-b',
      timestamp: freshTimestamp,
      body: spoofBody,
    );
    final spoofResponse = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/webhooks/fulfillment/inkarr-b'),
        headers: <String, String>{
          'content-type': 'application/json',
          'x-uniseerr-signature': spoofSig,
          'x-uniseerr-timestamp': freshTimestamp,
        },
        body: spoofBody,
      ),
    );
    expect(spoofResponse.statusCode, 403);

    // 2. Expired timestamp (>300s) -> 401!
    final validBody = utf8.encode(
      jsonEncode(<String, Object?>{
        'instanceId': 'inkarr-a',
        'remoteRequestId': 'remote-1',
        'uniseerrRequestId': requestRow.id,
        'status': 'downloading',
        'progressPercent': 50.0,
        'stage': 'downloading',
        'isAdult': false,
      }),
    );
    final staleSig = HmacWebhookSigner.sign(
      secret: 'secret-a',
      timestamp: staleTimestamp,
      body: validBody,
    );
    final staleResponse = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/webhooks/fulfillment/inkarr-a'),
        headers: <String, String>{
          'content-type': 'application/json',
          'x-uniseerr-signature': staleSig,
          'x-uniseerr-timestamp': staleTimestamp,
        },
        body: validBody,
      ),
    );
    expect(staleResponse.statusCode, 401);

    // 3. Invalid signature -> 401!
    final badSigResponse = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/webhooks/fulfillment/inkarr-a'),
        headers: <String, String>{
          'content-type': 'application/json',
          'x-uniseerr-signature': 'sha256=deadbeef',
          'x-uniseerr-timestamp': freshTimestamp,
        },
        body: validBody,
      ),
    );
    expect(badSigResponse.statusCode, 401);

    // 4. Valid HMAC from owning Instance A -> 200 and updates progress!
    final validSig = HmacWebhookSigner.sign(
      secret: 'secret-a',
      timestamp: freshTimestamp,
      body: validBody,
    );
    final mixed = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/webhooks/fulfillment/inkarr-a'),
        headers: <String, String>{
          'content-type': 'application/json',
          'x-webhook-signature': validSig,
          'x-uniseerr-timestamp': freshTimestamp,
        },
        body: validBody,
      ),
    );
    expect(mixed.statusCode, 401);
    final okResponse = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/webhooks/fulfillment/inkarr-a'),
        headers: <String, String>{
          'content-type': 'application/json',
          'x-uniseerr-signature': validSig,
          'x-uniseerr-timestamp': freshTimestamp,
        },
        body: validBody,
      ),
    );
    expect(okResponse.statusCode, 200);
    final updated = database.getMediaRequestById(requestRow.id)!;
    expect(updated.status, RequestStatus.downloading);
    expect(updated.progressPercent, 50.0);
    database.updateMediaRequest(
      requestRow.id,
      status: RequestStatus.available,
      progressPercent: 100,
    );
    final replay = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/webhooks/fulfillment/inkarr-a'),
        headers: {
          'content-type': 'application/json',
          'x-webhook-signature': validSig,
          'x-webhook-timestamp': freshTimestamp,
        },
        body: validBody,
      ),
    );
    expect(replay.statusCode, 200);
    expect((jsonDecode(await replay.readAsString()) as Map)['ignored'], isTrue);
    expect(
      database.getMediaRequestById(requestRow.id)!.status,
      RequestStatus.available,
    );
  });

  test('Per-user Retail session syncs to Inkarr/Phonarr and request dispatch routes to Radarr/Sonarr/Scryer/Inkarr/Phonarr with quotas', () async {
    late final UniseerrApp app;
    final capturedCalls = <String>[];
    final mockInternal = MockClient((request) async {
      capturedCalls.add(
        '${request.method} ${request.url.host}${request.url.path}',
      );
      final host = request.url.host;
      final path = request.url.path;

      if (host == 'radarr') {
        if (path == '/api/v3/rootfolder') {
          return http.Response(
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{'id': 1, 'path': '/movies'},
            ]),
            200,
          );
        }
        if (path == '/api/v3/qualityprofile') {
          return http.Response(
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{'id': 1, 'name': 'HD'},
            ]),
            200,
          );
        }
        if (path == '/api/v3/movie' && request.method == 'POST') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'id': 42,
              'title': 'Dune',
              'tmdbId': 438631,
              'monitored': true,
              'hasFile': false,
            }),
            201,
          );
        }
      }
      if (host == 'sonarr') {
        if (path == '/api/v3/rootfolder') {
          return http.Response(
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{'id': 1, 'path': '/tv'},
            ]),
            200,
          );
        }
        if (path == '/api/v3/qualityprofile') {
          return http.Response(
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{'id': 2, 'name': 'HD'},
            ]),
            200,
          );
        }
        if (path == '/api/v3/series' && request.method == 'POST') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'id': 99,
              'title': 'Frieren',
              'tvdbId': 424536,
              'monitored': true,
              'statistics': <String, Object?>{
                'episodeFileCount': 0,
                'episodeCount': 28,
              },
            }),
            201,
          );
        }
      }
      if (host == 'scryer' && path == '/health') {
        return http.Response('OK', 200);
      }
      if (host == 'scryer' && path == '/graphql') {
        return http.Response(
          jsonEncode(<String, Object?>{
            'data': <String, Object?>{
              'addTitleAndQueueDownload': <String, Object?>{
                'title': <String, Object?>{
                  'id': 'scryer-1',
                  'name': 'Mob Psycho',
                },
                'downloadJobId': 'job-1',
              },
            },
          }),
          200,
        );
      }
      if ((host == 'inkarr' || host == 'phonarr') &&
          path.endsWith('/providers/${store.key}/session')) {
        return http.Response('', 204);
      }
      if ((host == 'inkarr' || host == 'phonarr') &&
          path == '/api/v1/requests') {
        // A worker can start before its queued response reaches the portal.
        if (host == 'inkarr') {
          final payload = jsonDecode(request.body) as Map<String, dynamic>;
          final body = utf8.encode(
            jsonEncode(<String, Object?>{
              'instanceId': 'inkarr-1',
              'remoteRequestId': 'inkarr-job-1',
              'uniseerrRequestId': payload['uniseerrRequestId'],
              'status': 'downloading',
              'progressPercent': 15.0,
              'stage': 'downloading',
              'isAdult': false,
            }),
          );
          final ts = '${DateTime.now().millisecondsSinceEpoch ~/ 1000}';
          final callback = await app.handler(
            shelf.Request(
              'POST',
              Uri.parse(
                'http://localhost:8080/api/v1/webhooks/fulfillment/inkarr-1',
              ),
              headers: <String, String>{
                'content-type': 'application/json',
                'x-webhook-timestamp': ts,
                'x-webhook-signature': HmacWebhookSigner.sign(
                  secret: 'test-hook',
                  timestamp: ts,
                  body: body,
                ),
              },
              body: body,
            ),
          );
          expect(callback.statusCode, 200);
        }
        return http.Response(
          jsonEncode(<String, Object?>{
            'remoteRequestId': '$host-job-1',
            'status': 'queued',
            'progressPercent': 5.0,
            'stage': 'queued',
          }),
          201,
        );
      }
      if (host == 'phonarr' && path == '/api/v1/library/RJ123456/extras/file') {
        return http.Response.bytes(_samplePng, 200);
      }
      if (host == 'phonarr' && path == '/api/v1/library/RJ123456/extras') {
        return http.Response(
          jsonEncode(<String, Object?>{
            'items': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'art.png',
                'title': 'Cover Art',
                'kind': 'image',
                'mimeType': 'image/png',
              },
            ],
          }),
          200,
        );
      }
      return http.Response('unexpected $host $path', 500);
    });

    final database = UniseerrDatabase.inMemory();
    app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path),
      database: database,
      internalHttpClient: mockInternal,
    );
    addTearDown(app.close);

    final admin = database.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
      allowAdult: false,
    );
    final user = database.createUser(
      username: 'member',
      displayName: 'Member',
      role: UserRole.user,
      quotaLimit: 1,
      autoApprove: false,
    );
    final adminKey =
        app.authService.createPersonalApiKey(user: admin, name: 'a')['key']
            as String;
    final userKey =
        app.authService.createPersonalApiKey(user: user, name: 'u')['key']
            as String;

    database
      ..createInstance(
        id: 'radarr-1',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr',
        baseUrl: 'http://radarr:7878',
        apiKey: 'r-key',
      )
      ..createInstance(
        id: 'sonarr-1',
        kind: ServiceInstanceKind.sonarr,
        name: 'Sonarr',
        baseUrl: 'http://sonarr:8989',
        apiKey: 's-key',
      )
      ..createInstance(
        id: 'scryer-1',
        kind: ServiceInstanceKind.scryer,
        name: 'Scryer',
        baseUrl: 'http://scryer:8080',
        apiKey: 'sc-key',
      )
      ..createInstance(
        id: 'inkarr-1',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr',
        baseUrl: 'http://inkarr:8081',
        apiKey: 'i-key',
        webhookSecret: 'test-hook',
      )
      ..createInstance(
        id: 'phonarr-1',
        kind: ServiceInstanceKind.phonarr,
        name: 'Phonarr',
        baseUrl: 'http://phonarr:8082',
        apiKey: 'p-key',
      );

    final healthResponse = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/instances/scryer-1/test'),
        headers: <String, String>{
          'x-api-key': adminKey,
          'content-type': 'application/json',
        },
        body: '{}',
      ),
    );
    expect(healthResponse.statusCode, 200);
    expect(
      await healthResponse.readAsString(),
      contains('Scryer health check passed. API key not verified.'),
    );
    expect(capturedCalls, isNot(contains('POST scryer/graphql')));

    // 1. Retail session sync hits BOTH Inkarr and Phonarr and never echoes cookies.
    final syncResponse = await app.handler(
      shelf.Request(
        'PUT',
        Uri.parse(
          'http://localhost:8080/api/v1/users/me/providers/${store.key}/session',
        ),
        headers: <String, String>{
          'x-api-key': userKey,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{
          'cookie': '__Retail_SID=super-secret-cookie-value',
        }),
      ),
    );
    expect(syncResponse.statusCode, 200);
    final syncBody = await syncResponse.readAsString();
    expect(syncBody, isNot(contains('super-secret-cookie-value')));
    expect(
      capturedCalls,
      contains(
        'PUT inkarr/api/v1/users/${user.id}/providers/${store.key}/session',
      ),
    );
    expect(
      capturedCalls,
      contains(
        'PUT phonarr/api/v1/users/${user.id}/providers/${store.key}/session',
      ),
    );

    // 2. Member quota enforcement: 1st request allowed (pending), 2nd returns 429!
    final firstUserReq = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/requests'),
        headers: <String, String>{
          'x-api-key': userKey,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{
          'mediaType': 'movie',
          'providerId': 'tmdb',
          'externalId': '438631',
          'title': 'Dune',
          'isAdult': false,
        }),
      ),
    );
    expect(firstUserReq.statusCode, 201);
    final firstJson =
        jsonDecode(await firstUserReq.readAsString()) as Map<String, Object?>;
    expect(firstJson['status'], 'pending');

    final secondUserReq = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/requests'),
        headers: <String, String>{
          'x-api-key': userKey,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{
          'mediaType': 'movie',
          'providerId': 'tmdb',
          'externalId': '693134',
          'title': 'Dune Part Two',
          'isAdult': false,
        }),
      ),
    );
    expect(secondUserReq.statusCode, 429);

    // 3. Admin approves -> dispatches to Radarr!
    final approve = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8080/api/v1/requests/${firstJson['id']}/approve',
        ),
        headers: <String, String>{
          'x-api-key': adminKey,
          'content-type': 'application/json',
        },
        body: '{}',
      ),
    );
    expect(approve.statusCode, 200);
    expect(capturedCalls, contains('POST radarr/api/v3/movie'));

    // 4. Admin dispatches TV (Sonarr), Anime (Scryer), Manga (Inkarr), Audio (Phonarr).
    for (final reqBody in <Map<String, Object?>>[
      <String, Object?>{
        'mediaType': 'tv',
        'providerId': 'tvdb',
        'externalId': '424536',
        'title': 'Frieren',
        'isAdult': false,
      },
      <String, Object?>{
        'mediaType': 'anime',
        'providerId': 'anilist',
        'externalId': '21507',
        'title': 'Mob Psycho',
        'isAdult': false,
      },
      <String, Object?>{
        'mediaType': 'manga',
        'providerId': store.key,
        'externalId': 'RJ123456',
        'title': 'Sample Manga',
        'isAdult': false,
      },
      <String, Object?>{
        'mediaType': 'audio',
        'providerId': store.key,
        'externalId': 'RJ123456',
        'title': 'Sample Audio',
        'isAdult': false,
      },
    ]) {
      final response = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8080/api/v1/requests'),
          headers: <String, String>{
            'x-api-key': adminKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(reqBody),
        ),
      );
      expect(response.statusCode, 201);
      if (reqBody['mediaType'] == 'manga') {
        final result =
            jsonDecode(await response.readAsString()) as Map<String, dynamic>;
        expect(result['status'], 'downloading');
        expect(result['progressPercent'], 15.0);
      }
    }
    expect(capturedCalls, contains('POST sonarr/api/v3/series'));
    expect(capturedCalls, contains('POST scryer/graphql'));
    expect(capturedCalls, contains('POST inkarr/api/v1/requests'));
    expect(capturedCalls, contains('POST phonarr/api/v1/requests'));

    // 5. Extras file proxy preserves sandbox CSP & nosniff.
    database.upsertLibraryItem(
      id: CanonicalMediaId(
        mediaType: MediaType.audio,
        providerId: store.key,
        externalId: 'RJ123456',
      ),
      title: 'Sample Audio',
      isAdult: false,
      instanceId: 'phonarr-1',
    );
    final extraFile = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8080/api/v1/library/audio/${store.key}/RJ123456/extras/file?id=art.png',
        ),
        headers: <String, String>{'x-api-key': userKey},
      ),
    );
    expect(extraFile.statusCode, 200);
    expect(
      extraFile.headers['content-security-policy'],
      "default-src 'none'; sandbox",
    );
    expect(extraFile.headers['x-content-type-options'], 'nosniff');
    expect(extraFile.headers['content-type'], 'image/png');
  });

  test('Round 1 portal regressions: H2 webhook ratchet, H4 sync RBAC/dedup, M2 disabled/terminal webhook, M3 400 parsing, M4 Retail covers, L2 target validation, L3 quota reset, L5 extras limit', () async {
    final now = DateTime.utc(2026, 12, 23, 21, 30);
    var radarrSyncCalls = 0;
    final syncCompleter = Completer<void>();
    final mockInternal = MockClient((request) async {
      if (request.url.host == 'radarr' && request.url.path == '/api/v3/movie') {
        radarrSyncCalls += 1;
        await syncCompleter.future;
        return http.Response('[]', 200);
      }
      if (request.url.host == 'phonarr' &&
          request.url.path == '/api/v1/library/RJ888888/extras/file') {
        return http.Response.bytes(Uint8List(64), 200);
      }
      return http.Response('not found', 404);
    });
    final mockRetail = await purchaseFixture('purchase_cover');

    final database = UniseerrDatabase.inMemory()
      ..setSetting('allowAdultContent', 'true');
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, allowAdultContent: true),
      database: database,
      internalHttpClient: mockInternal,
      providerHttpClient: mockRetail,
      clock: () => now,
    );
    addTearDown(app.close);

    final admin = database.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
      allowAdult: true,
    );
    final member = database.createUser(
      username: 'member',
      displayName: 'Member',
      role: UserRole.user,
      allowAdult: true,
      quotaLimit: 1,
    );
    final adminKey =
        app.authService.createPersonalApiKey(user: admin, name: 'a')['key']
            as String;
    final memberKey =
        app.authService.createPersonalApiKey(user: member, name: 'm')['key']
            as String;

    database
      ..createInstance(
        id: 'radarr-1',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr',
        baseUrl: 'http://radarr:7878',
        apiKey: 'r-key',
        mediaTypes: const <MediaType>[MediaType.movie],
      )
      ..createInstance(
        id: 'inkarr-active',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr Active',
        baseUrl: 'http://inkarr-active:8080',
        apiKey: 'i-key',
        webhookSecret: 'secret-active',
        mediaTypes: const <MediaType>[MediaType.manga],
      )
      ..createInstance(
        id: 'inkarr-disabled',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr Disabled',
        baseUrl: 'http://inkarr-disabled:8080',
        apiKey: 'i-key',
        webhookSecret: 'secret-disabled',
        enabled: false,
        mediaTypes: const <MediaType>[MediaType.manga],
      )
      ..createInstance(
        id: 'phonarr-1',
        kind: ServiceInstanceKind.phonarr,
        name: 'Phonarr',
        baseUrl: 'http://phonarr:8082',
        apiKey: 'p-key',
        mediaTypes: const <MediaType>[MediaType.audio],
      );

    // H4: non-admin POST /api/v1/library/sync -> 403; concurrent syncAll deduplicates.
    final nonAdminSync = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/library/sync'),
        headers: <String, String>{
          'x-api-key': memberKey,
          'content-type': 'application/json',
        },
        body: '{}',
      ),
    );
    expect(nonAdminSync.statusCode, 403);
    final sync1 = app.librarySyncService.syncAll();
    final sync2 = app.librarySyncService.syncAll();
    syncCompleter.complete();
    final results = await Future.wait(<Future<Map<String, Object?>>>[
      sync1,
      sync2,
    ]);
    expect(radarrSyncCalls, 1);
    expect(results[0]['synced'], results[1]['synced']);

    // M2 + H2: disabled instance webhook rejected (401); adult webhook ratchets request; cancelled/denied ignored.
    final ts = '${now.millisecondsSinceEpoch ~/ 1000}';
    final disabledBody = utf8.encode(
      jsonEncode(<String, Object?>{
        'instanceId': 'inkarr-disabled',
        'remoteRequestId': 'r-dis',
        'status': 'downloading',
        'progressPercent': 10.0,
        'stage': 'downloading',
        'isAdult': false,
      }),
    );
    final disabledResp = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8080/api/v1/webhooks/fulfillment/inkarr-disabled',
        ),
        headers: <String, String>{
          'content-type': 'application/json',
          'x-uniseerr-signature': HmacWebhookSigner.sign(
            secret: 'secret-disabled',
            timestamp: ts,
            body: disabledBody,
          ),
          'x-uniseerr-timestamp': ts,
        },
        body: disabledBody,
      ),
    );
    expect(disabledResp.statusCode, 401);

    final ratchetReq = database.createMediaRequest(
      mediaId: CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: store.key,
        externalId: 'RJ333333',
      ),
      title: 'Ratchet Target',
      isAdult: false,
      status: RequestStatus.submitted,
      fulfillmentInstanceId: 'inkarr-active',
      remoteRequestId: 'r-ratchet',
    );
    final adultHookBody = utf8.encode(
      jsonEncode(<String, Object?>{
        'instanceId': 'inkarr-active',
        'remoteRequestId': 'r-ratchet',
        'uniseerrRequestId': ratchetReq.id,
        'status': 'downloading',
        'progressPercent': 25.0,
        'stage': 'downloading',
        'isAdult': true,
      }),
    );
    final adultHookResp = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8080/api/v1/webhooks/fulfillment/inkarr-active',
        ),
        headers: <String, String>{
          'content-type': 'application/json',
          'x-uniseerr-signature': HmacWebhookSigner.sign(
            secret: 'secret-active',
            timestamp: ts,
            body: adultHookBody,
          ),
          'x-uniseerr-timestamp': ts,
        },
        body: adultHookBody,
      ),
    );
    expect(adultHookResp.statusCode, 200);
    expect(database.getMediaRequestById(ratchetReq.id)!.isAdult, isTrue);

    final cancelledReq = database.createMediaRequest(
      mediaId: CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: store.key,
        externalId: 'RJ444444',
      ),
      title: 'Cancelled Target',
      isAdult: false,
      status: RequestStatus.cancelled,
      fulfillmentInstanceId: 'inkarr-active',
      remoteRequestId: 'r-cancel',
    );
    final resurrectBody = utf8.encode(
      jsonEncode(<String, Object?>{
        'instanceId': 'inkarr-active',
        'remoteRequestId': 'r-cancel',
        'uniseerrRequestId': cancelledReq.id,
        'status': 'available',
        'progressPercent': 100.0,
        'stage': 'completed',
        'libraryExternalId': 'RJ444444',
        'isAdult': false,
      }),
    );
    final resurrectResp = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8080/api/v1/webhooks/fulfillment/inkarr-active',
        ),
        headers: <String, String>{
          'content-type': 'application/json',
          'x-uniseerr-signature': HmacWebhookSigner.sign(
            secret: 'secret-active',
            timestamp: ts,
            body: resurrectBody,
          ),
          'x-uniseerr-timestamp': ts,
        },
        body: resurrectBody,
      ),
    );
    expect(resurrectResp.statusCode, 200);
    expect(
      database.getMediaRequestById(cancelledReq.id)!.status,
      RequestStatus.cancelled,
    );
    expect(
      database.getLibraryItem(
        CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: store.key,
          externalId: 'RJ444444',
        ),
      ),
      isNull,
    );

    // M3: queued/declined query aliases return 200; invalid enums/URLs/encoding return 400 (never 500).
    database.createMediaRequest(
      mediaId: const CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '777',
      ),
      title: 'Declined Movie',
      isAdult: false,
      status: RequestStatus.denied,
    );
    final queuedFilter = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8080/api/v1/requests?status=queued'),
        headers: <String, String>{'x-api-key': adminKey},
      ),
    );
    expect(queuedFilter.statusCode, 200);
    final declinedFilter = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8080/api/v1/requests?status=declined'),
        headers: <String, String>{'x-api-key': adminKey},
      ),
    );
    expect(declinedFilter.statusCode, 200);
    expect(
      (jsonDecode(await declinedFilter.readAsString())
          as Map<String, Object?>)['items'],
      hasLength(1),
    );

    for (final badRequest in <shelf.Request>[
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8080/api/v1/requests?status=bogus'),
        headers: <String, String>{'x-api-key': adminKey},
      ),
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8080/api/v1/discover/%ZZ/tmdb/1'),
        headers: <String, String>{'x-api-key': adminKey},
      ),
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/requests'),
        headers: <String, String>{
          'x-api-key': adminKey,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{
          'mediaType': 'bogus',
          'providerId': 'tmdb',
          'externalId': '1',
          'title': 'Bad',
          'isAdult': false,
        }),
      ),
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/instances'),
        headers: <String, String>{
          'x-api-key': adminKey,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{
          'kind': 'bogus',
          'name': 'Bad',
          'baseUrl': 'http://bad:8080',
        }),
      ),
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/instances'),
        headers: <String, String>{
          'x-api-key': adminKey,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{
          'kind': 'radarr',
          'name': 'Bad URL',
          'baseUrl': 'ftp://bad:8080',
        }),
      ),
      shelf.Request(
        'PATCH',
        Uri.parse('http://localhost:8080/api/v1/users/${member.id}'),
        headers: <String, String>{
          'x-api-key': adminKey,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{'role': 'superadmin'}),
      ),
    ]) {
      final resp = await app.handler(badRequest);
      expect(
        resp.statusCode,
        400,
        reason: 'Expected 400 for ${badRequest.method} ${badRequest.url}',
      );
    }

    // M4: /api/v1/users/me/providers/${store.key}/purchases returns opaque /api/v1/covers/token/<64-hex> URLs.
    await app.providerService.sessions.store(admin.id, store.key).save(
      <ProviderCookie>[
        ProviderCookie(
          name: '__Retail_SID',
          value: 'sid-test',
          domain: '.$cookieDomain',
        ),
      ],
    );
    final purchasesResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8080/api/v1/users/me/providers/${store.key}/purchases',
        ),
        headers: <String, String>{'x-api-key': adminKey},
      ),
    );
    expect(purchasesResp.statusCode, 200);
    final purchasesBody = await purchasesResp.readAsString();
    expect(purchasesBody, isNot(contains(coverHost)));
    final purchasedItems =
        (jsonDecode(purchasesBody) as Map<String, Object?>)['items'] as List;
    final purchasedCover =
        (purchasedItems.single as Map<String, Object?>)['coverUrl'] as String;
    expect(
      purchasedCover,
      matches(RegExp(r'^/api/v1/covers/token/[0-9a-f]{64}$')),
    );

    // L2: missing, disabled, and incompatible targetInstanceId fail without consuming quota.
    for (final caseEntry in const <List<Object>>[
      <Object>['missing-id', 404],
      <Object>['inkarr-disabled', 404],
      <Object>['inkarr-active', 400],
    ]) {
      final resp = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8080/api/v1/requests'),
          headers: <String, String>{
            'x-api-key': memberKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{
            'mediaType': 'movie',
            'providerId': 'tmdb',
            'externalId': '999',
            'title': 'Bad Target',
            'isAdult': false,
            'targetInstanceId': caseEntry[0],
          }),
        ),
      );
      expect(resp.statusCode, caseEntry[1]);
    }
    expect(app.authService.countUserQuotaUsed(member), 0);

    // L3: PATCH /api/v1/users/<id> with quotaLimit: null clears custom quotaLimit.
    final clearQuotaResp = await app.handler(
      shelf.Request(
        'PATCH',
        Uri.parse('http://localhost:8080/api/v1/users/${member.id}'),
        headers: <String, String>{
          'x-api-key': adminKey,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{'quotaLimit': null}),
      ),
    );
    expect(clearQuotaResp.statusCode, 200);
    expect(database.getUserById(member.id)!.quotaLimit, isNull);

    // L5: LibrarySyncService enforces maxExtraFileBytes (and passes it to InternalHttpClient).
    database.upsertLibraryItem(
      id: CanonicalMediaId(
        mediaType: MediaType.audio,
        providerId: store.key,
        externalId: 'RJ888888',
      ),
      title: 'Oversized Extra',
      isAdult: false,
      instanceId: 'phonarr-1',
    );
    final limitedSyncService = LibrarySyncService(
      database: database,
      integrationService: app.integrationService,
      coverStore: app.coverStore,
      httpClient: mockInternal,
      maxExtraFileBytes: 16,
    );
    await expectLater(
      () => limitedSyncService.fetchExtraFile(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.audio,
          providerId: store.key,
          externalId: 'RJ888888',
        ),
        assetId: 'big.bin',
        serverAllowAdult: true,
        userAllowAdult: true,
      ),
      throwsA(isA<UpstreamError>()),
    );
  });

  test('Round 2 regressions: options stripping, cover media ratchet, approval re-validation, instance adult ratchet, Retail adult filtering, release ratchet, user disable session revocation, and browse provider forwarding', () async {
    final syncedHosts = <String>[];
    final revokedHosts = <String>[];
    final notifiedUrls = <String>[];

    final mockInternal = MockClient((request) async {
      final host = request.url.host;
      final path = request.url.path;
      if ((host == 'inkarr-sfw' || host == 'inkarr-adult') &&
          path.endsWith('/providers/${store.key}/session')) {
        if (request.method == 'PUT') {
          syncedHosts.add(host);
        } else if (request.method == 'DELETE') {
          revokedHosts.add(host);
        }
        return http.Response('', 204);
      }
      if (host == 'radarr-1') {
        if (path == '/api/v3/rootfolder') {
          return http.Response(
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{'id': 1, 'path': '/movies'},
            ]),
            200,
          );
        }
        if (path == '/api/v3/qualityprofile') {
          return http.Response(
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{'id': 1, 'name': 'HD'},
            ]),
            200,
          );
        }
        if (path == '/api/v3/movie' && request.method == 'POST') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'id': 77,
              'title': 'Ratcheted Movie',
              'tmdbId': 500,
              'monitored': true,
              'hasFile': false,
            }),
            201,
          );
        }
      }
      if (host == 'inkarr-sfw' && path == '/api/v1/catalog/search') {
        if (request.url.queryParameters['providerId'] != 'example') {
          return http.Response('{"items":[]}', 200);
        }
        return http.Response(
          '{"items":[{"providerId":"example","externalId":"book","title":"Hit","contentRating":"safe"}]}',
          200,
        );
      }
      if (host == 'inkarr-sfw' && path == '/api/v1/releases') {
        return http.Response(
          jsonEncode(<String, Object?>{
            'items': <Map<String, Object?>>[
              <String, Object?>{
                'guid': 'rel-1',
                'indexerId': 1,
                'title': 'Release One',
                'sizeBytes': 1024,
                'protocol': 'direct',
              },
            ],
          }),
          200,
        );
      }
      return http.Response('unexpected $host $path', 500);
    });

    final mockNotify = MockClient((request) async {
      notifiedUrls.add(request.url.toString());
      return http.Response('ok', 200);
    });

    final mockTmdb = MockClient((request) async {
      return http.Response(
        jsonEncode(<String, Object?>{
          'results': <Map<String, Object?>>[
            <String, Object?>{
              'id': 11,
              'media_type': 'movie',
              'title': 'TMDB Hit',
              'adult': false,
            },
          ],
        }),
        200,
      );
    });

    final mockAniList = MockClient((request) async {
      return http.Response(
        jsonEncode(<String, Object?>{
          'data': <String, Object?>{
            'Page': <String, Object?>{
              'media': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 22,
                  'type': 'ANIME',
                  'isAdult': false,
                  'title': <String, Object?>{'english': 'AniList Hit'},
                },
              ],
            },
          },
        }),
        200,
      );
    });

    final database = UniseerrDatabase.inMemory()
      ..setSetting('allowAdultContent', 'true')
      ..setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw')
      ..setSetting('adultWebhookUrl', 'https://hooks.example.com/adult');
    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        allowAdultContent: true,
        anilistEnabled: true,
      ),
      database: database,
      internalHttpClient: mockInternal,
      notificationHttpClient: mockNotify,
      tmdbClient: TmdbClient(apiKey: 'tmdb-key', httpClient: mockTmdb),
      anilistClient: AniListClient(httpClient: mockAniList),
    );
    addTearDown(app.close);

    final adminAdult = database.createInitialAdmin(
      username: 'admin-adult',
      displayName: 'Adult Admin',
      allowAdult: true,
    );
    final adminSfw = database.createUser(
      username: 'admin-sfw',
      displayName: 'SFW Admin',
      role: UserRole.admin,
      allowAdult: false,
    );
    final memberSfw = database.createUser(
      username: 'member-sfw',
      displayName: 'SFW Member',
      role: UserRole.user,
      allowAdult: false,
      autoApprove: false,
    );
    final adminAdultKey =
        app.authService.createPersonalApiKey(
              user: adminAdult,
              name: 'a1',
            )['key']
            as String;
    final memberSfwKey =
        app.authService.createPersonalApiKey(user: memberSfw, name: 'm1')['key']
            as String;

    database
      ..createInstance(
        id: 'radarr-1',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr 1',
        baseUrl: 'http://radarr-1:7878',
        apiKey: 'r-key',
        mediaTypes: const <MediaType>[MediaType.movie],
        isAdult: false,
      )
      ..createInstance(
        id: 'inkarr-sfw',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr SFW',
        baseUrl: 'http://inkarr-sfw:8080',
        apiKey: 'i-sfw',
        mediaTypes: const <MediaType>[MediaType.manga],
        isAdult: false,
      )
      ..createInstance(
        id: 'inkarr-adult',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr Adult',
        baseUrl: 'http://inkarr-adult:8080',
        apiKey: 'i-adult',
        mediaTypes: const <MediaType>[MediaType.manga],
        isAdult: true,
      );

    // H1a: Reserved keys in payload['options'] are stripped.
    final createdReq = await app.requestService.createRequest(
      requester: memberSfw,
      serverAllowAdult: true,
      payload: <String, Object?>{
        'mediaType': 'movie',
        'providerId': 'tmdb',
        'externalId': '500',
        'title': 'Safe Movie',
        'isAdult': false,
        'note': 'Real note',
        'targetInstanceId': 'radarr-1',
        'options': <String, Object?>{
          'coverUrl': 'https://evil.example/cover.png',
          'targetInstanceId': 'inkarr-adult',
          'note': 'Spoofed note',
          'releaseId': 'evil:1:guid',
          'releaseTitle': 'Spoofed Release',
          'customFlag': true,
        },
      },
    );
    final reqId = int.parse(createdReq['id'] as String);
    final storedReq = database.getMediaRequestById(reqId)!;
    expect(storedReq.options['coverUrl'], isNull);
    expect(storedReq.options['targetInstanceId'], 'radarr-1');
    expect(storedReq.options['note'], 'Real note');
    expect(storedReq.options['releaseId'], isNull);
    expect(storedReq.options['releaseTitle'], isNull);
    expect(storedReq.options['customFlag'], isTrue);

    // H1b: coverStore.isMediaAdult ratchets createRequest to adult (denied for SFW).
    final coverAdultId = CanonicalMediaId(
      mediaType: MediaType.manga,
      providerId: store.key,
      externalId: 'RJ777001',
    );
    app.coverStore.registerCover(
      mediaId: coverAdultId,
      isAdult: true,
      remoteUrl: 'https://$coverHost/adult-cover.jpg',
    );
    expect(app.coverStore.isMediaAdult(coverAdultId), isTrue);
    await expectLater(
      () => app.requestService.createRequest(
        requester: memberSfw,
        serverAllowAdult: true,
        payload: <String, Object?>{
          'mediaType': 'manga',
          'providerId': store.key,
          'externalId': 'RJ777001',
          'title': 'Disguised Work',
          'isAdult': false,
        },
      ),
      throwsA(isA<ForbiddenError>()),
    );

    // L1: searchReleases denies SFW users for media known adult via coverStore or request.
    await expectLater(
      () => app.discoverService.searchReleases(
        query: 'Disguised',
        mediaType: MediaType.manga,
        providerId: store.key,
        externalId: 'RJ777001',
        serverAllowAdult: true,
        userAllowAdult: false,
      ),
      throwsA(isA<ForbiddenError>()),
    );
    final requestAdultId = CanonicalMediaId(
      mediaType: MediaType.manga,
      providerId: store.key,
      externalId: 'RJ777002',
    );
    database.createMediaRequest(
      mediaId: requestAdultId,
      title: 'Adult Req Only',
      isAdult: true,
      status: RequestStatus.pending,
    );
    await expectLater(
      () => app.discoverService.searchReleases(
        query: 'Adult',
        mediaType: MediaType.manga,
        providerId: store.key,
        externalId: 'RJ777002',
        serverAllowAdult: true,
        userAllowAdult: false,
      ),
      throwsA(isA<ForbiddenError>()),
    );

    // H1c: approveRequest re-validates targetInstanceId & enforces AdultPolicy when target is adult.
    // 1) Incompatible mediaType -> 400
    final badTypeReq = database.createMediaRequest(
      mediaId: const CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '501',
      ),
      title: 'Mismatch Target',
      isAdult: false,
      status: RequestStatus.pending,
      fulfillmentInstanceId: 'inkarr-sfw',
    );
    await expectLater(
      () => app.requestService.approveRequest(
        admin: adminAdult,
        serverAllowAdult: true,
        requestId: badTypeReq.id,
      ),
      throwsA(isA<ValidationError>()),
    );
    expect(
      database.getMediaRequestById(badTypeReq.id)!.status,
      RequestStatus.pending,
    );

    // 2) Target flipped to adult via options -> ratchets request, denies SFW admin, notifies adult channel for adult admin.
    final flippedReq = database.createMediaRequest(
      mediaId: const CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '502',
      ),
      title: 'Ratcheted Movie',
      isAdult: false,
      status: RequestStatus.pending,
      fulfillmentInstanceId: 'radarr-1',
    );
    // Flip radarr-1 to adult via PATCH /api/v1/instances/<id> (M1).
    database.upsertLibraryItem(
      id: const CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '503',
      ),
      title: 'Existing Radarr Library Item',
      isAdult: false,
      instanceId: 'radarr-1',
    );
    app.discoverService.cache.set(
      'sfw:discover:all:1',
      <Map<String, Object?>>[],
    );
    final patchInstanceResp = await app.handler(
      shelf.Request(
        'PATCH',
        Uri.parse('http://localhost:8080/api/v1/instances/radarr-1'),
        headers: <String, String>{
          'x-api-key': adminAdultKey,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{'isAdult': true}),
      ),
    );
    expect(patchInstanceResp.statusCode, 200);
    expect(app.discoverService.cache.get('sfw:discover:all:1'), isNull);
    expect(
      database
          .getLibraryItem(
            const CanonicalMediaId(
              mediaType: MediaType.movie,
              providerId: 'tmdb',
              externalId: '503',
            ),
          )!
          .isAdult,
      isTrue,
    );
    expect(database.getMediaRequestById(flippedReq.id)!.isAdult, isTrue);

    // Also test a request whose options.targetInstanceId points to adult radarr-1 while row is still isAdult=false.
    final optionTargetReq = database.createMediaRequest(
      mediaId: const CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '500',
      ),
      title: 'Option Target Movie',
      isAdult: false,
      status: RequestStatus.pending,
      options: const <String, Object?>{'targetInstanceId': 'radarr-1'},
    );
    await expectLater(
      () => app.requestService.approveRequest(
        admin: adminSfw,
        serverAllowAdult: true,
        requestId: optionTargetReq.id,
      ),
      throwsA(isA<ForbiddenError>()),
    );
    expect(database.getMediaRequestById(optionTargetReq.id)!.isAdult, isTrue);
    expect(
      database.getMediaRequestById(optionTargetReq.id)!.status,
      RequestStatus.pending,
    );

    notifiedUrls.clear();
    await app.requestService.approveRequest(
      admin: adminAdult,
      serverAllowAdult: true,
      requestId: optionTargetReq.id,
    );
    expect(notifiedUrls, const <String>['https://hooks.example.com/adult']);

    // M1: POST and DELETE instance also invalidate discover cache.
    app.discoverService.cache.set(
      'sfw:discover:all:1',
      <Map<String, Object?>>[],
    );
    final createInstResp = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/instances'),
        headers: <String, String>{
          'x-api-key': adminAdultKey,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{
          'id': 'temp-inst',
          'kind': 'inkarr',
          'name': 'Temp',
          'baseUrl': 'http://temp-inkarr:8080',
        }),
      ),
    );
    expect(createInstResp.statusCode, 201);
    expect(app.discoverService.cache.get('sfw:discover:all:1'), isNull);

    app.discoverService.cache.set(
      'sfw:discover:all:1',
      <Map<String, Object?>>[],
    );
    final deleteInstResp = await app.handler(
      shelf.Request(
        'DELETE',
        Uri.parse('http://localhost:8080/api/v1/instances/temp-inst'),
        headers: <String, String>{'x-api-key': adminAdultKey},
      ),
    );
    expect(deleteInstResp.statusCode, 204);
    expect(app.discoverService.cache.get('sfw:discover:all:1'), isNull);

    // M4: Retail status/save filter adult instances for SFW user; DELETE revokes all.
    final sfwStatusResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8080/api/v1/users/me/providers/${store.key}/session',
        ),
        headers: <String, String>{'x-api-key': memberSfwKey},
      ),
    );
    expect(sfwStatusResp.statusCode, 200);
    final sfwSyncedList =
        (jsonDecode(await sfwStatusResp.readAsString())
                as Map<String, Object?>)['syncedInstances']
            as List;
    expect(
      sfwSyncedList.map((entry) => (entry as Map)['instanceId']),
      const <String>['inkarr-sfw'],
    );

    final saveSfwResp = await app.handler(
      shelf.Request(
        'PUT',
        Uri.parse(
          'http://localhost:8080/api/v1/users/me/providers/${store.key}/session',
        ),
        headers: <String, String>{
          'x-api-key': memberSfwKey,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{'cookie': '__Retail_SID=sfw123'}),
      ),
    );
    expect(saveSfwResp.statusCode, 200);
    expect(syncedHosts, const <String>['inkarr-sfw']);

    final revokeSfwResp = await app.handler(
      shelf.Request(
        'DELETE',
        Uri.parse(
          'http://localhost:8080/api/v1/users/me/providers/${store.key}/session',
        ),
        headers: <String, String>{'x-api-key': memberSfwKey},
      ),
    );
    expect(revokeSfwResp.statusCode, 204);
    expect(
      revokedHosts,
      containsAll(const <String>['inkarr-sfw', 'inkarr-adult']),
    );

    // L2: Disabling an active user revokes all their sessions.
    final tokenHash = sha256Hex('member-session-token');
    database.createSession(
      tokenHash: tokenHash,
      userId: memberSfw.id,
      expiresAt: DateTime.now().toUtc().add(const Duration(days: 1)),
    );
    expect(database.getSession(tokenHash), isNotNull);
    final disableResp = await app.handler(
      shelf.Request(
        'PATCH',
        Uri.parse('http://localhost:8080/api/v1/users/${memberSfw.id}'),
        headers: <String, String>{
          'x-api-key': adminAdultKey,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{'enabled': false}),
      ),
    );
    expect(disableResp.statusCode, 200);
    expect(database.getSession(tokenHash), isNull);

    // L3: browseCatalog with query forwards providerId.
    final scoped = await app.discoverService.browseCatalog(
      mediaTypeFilter: 'manga',
      providerId: 'example',
      query: 'hit',
      serverAllowAdult: false,
      userAllowAdult: false,
    );
    final hit =
        (scoped['items']! as List<Object?>).single! as Map<String, Object?>;
    expect(hit['providerId'], 'example');
    expect(hit['title'], 'Hit');
    final browseResp = await app.discoverService.browseCatalog(
      mediaTypeFilter: 'all',
      providerId: 'anilist',
      query: 'hit',
      serverAllowAdult: false,
      userAllowAdult: false,
    );
    final browseItems = browseResp['items'] as List;
    expect(browseItems, isNotEmpty);
    expect(
      browseItems.every((entry) => (entry as Map)['providerId'] == 'anilist'),
      isTrue,
    );
    final browseAnimeResp = await app.discoverService.browseCatalog(
      mediaTypeFilter: 'anime',
      providerId: 'anilist',
      query: 'hit',
      serverAllowAdult: false,
      userAllowAdult: false,
    );
    final browseAnimeItems = browseAnimeResp['items'] as List;
    expect(browseAnimeItems, hasLength(1));
    expect((browseAnimeItems.single as Map)['providerId'], 'anilist');
  });

  test('Round 3 regressions: approveRequest local adult ratchet (R3-M2) and DiscoverService local adult ratchet (R3-L1)', () async {
    final notifiedUrls = <String>[];
    final mockInternal = MockClient((request) async {
      final host = request.url.host;
      final path = request.url.path;
      if (host == 'radarr-sfw' || host == 'radarr-adult') {
        if (path == '/api/v3/rootfolder') {
          return http.Response(
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{'id': 1, 'path': '/movies'},
            ]),
            200,
          );
        }
        if (path == '/api/v3/qualityprofile') {
          return http.Response(
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{'id': 1, 'name': 'HD'},
            ]),
            200,
          );
        }
        if (path == '/api/v3/movie' && request.method == 'POST') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'id': host == 'radarr-adult' ? 202 : 101,
              'title': 'Movie',
              'tmdbId': 601,
              'monitored': true,
              'hasFile': false,
            }),
            201,
          );
        }
      }
      return http.Response('unexpected $host $path', 500);
    });
    final mockNotify = MockClient((request) async {
      notifiedUrls.add(request.url.toString());
      return http.Response('ok', 200);
    });
    final mockTmdb = MockClient((request) async {
      final path = request.url.path;
      if (path.startsWith('/3/movie/')) {
        final movieId = int.parse(path.split('/').last);
        return http.Response(
          jsonEncode(<String, Object?>{
            'id': movieId,
            'title': 'Upstream SFW Title $movieId',
            'adult': false,
            'poster_path': '/poster_$movieId.jpg',
          }),
          200,
        );
      }
      return http.Response(
        jsonEncode(<String, Object?>{
          'results': <Map<String, Object?>>[
            <String, Object?>{
              'id': 701,
              'media_type': 'movie',
              'title': 'Lib Adult Discovery',
              'adult': false,
              'poster_path': '/701.jpg',
            },
            <String, Object?>{
              'id': 702,
              'media_type': 'movie',
              'title': 'Req Adult Discovery',
              'adult': false,
              'poster_path': '/702.jpg',
            },
            <String, Object?>{
              'id': 703,
              'media_type': 'movie',
              'title': 'Cover Adult Discovery',
              'adult': false,
              'poster_path': '/703.jpg',
            },
            <String, Object?>{
              'id': 704,
              'media_type': 'movie',
              'title': 'Clean SFW Discovery',
              'adult': false,
              'poster_path': '/704.jpg',
            },
          ],
        }),
        200,
      );
    });

    final database = UniseerrDatabase.inMemory()
      ..setSetting('allowAdultContent', 'true')
      ..setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw')
      ..setSetting('adultWebhookUrl', 'https://hooks.example.com/adult');
    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        allowAdultContent: true,
        anilistEnabled: false,
      ),
      database: database,
      internalHttpClient: mockInternal,
      notificationHttpClient: mockNotify,
      tmdbClient: TmdbClient(apiKey: 'tmdb-key', httpClient: mockTmdb),
    );
    addTearDown(app.close);

    final adminAdult = database.createInitialAdmin(
      username: 'admin-adult',
      displayName: 'Adult Admin',
      allowAdult: true,
    );
    final adminSfw = database.createUser(
      username: 'admin-sfw',
      displayName: 'SFW Admin',
      role: UserRole.admin,
      allowAdult: false,
    );
    final memberSfw = database.createUser(
      username: 'member-sfw',
      displayName: 'SFW Member',
      role: UserRole.user,
      allowAdult: false,
    );
    final adminAdultKey =
        app.authService.createPersonalApiKey(
              user: adminAdult,
              name: 'adult',
            )['key']
            as String;
    final memberSfwKey =
        app.authService.createPersonalApiKey(
              user: memberSfw,
              name: 'sfw',
            )['key']
            as String;

    database
      ..createInstance(
        id: 'radarr-sfw',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr SFW',
        baseUrl: 'http://radarr-sfw:7878',
        apiKey: 'r-sfw',
        mediaTypes: const <MediaType>[MediaType.movie],
        isAdult: false,
      )
      ..createInstance(
        id: 'radarr-adult',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr Adult',
        baseUrl: 'http://radarr-adult:7878',
        apiKey: 'r-adult',
        mediaTypes: const <MediaType>[MediaType.movie],
        isAdult: true,
      );

    // R3-M2: Pending SFW requests whose canonical media later becomes adult via
    // library_items, coverStore, or another adult request.
    final sources = <String, CanonicalMediaId>{
      'library': const CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '601',
      ),
      'cover': const CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '602',
      ),
      'request': const CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '603',
      ),
    };
    final pendingBySource = <String, MediaRequestRecord>{
      for (final entry in sources.entries)
        entry.key: database.createMediaRequest(
          mediaId: entry.value,
          title: 'Pending ${entry.key}',
          isAdult: false,
          requestedByUserId: memberSfw.id,
          status: RequestStatus.pending,
        ),
    };

    database.upsertLibraryItem(
      id: sources['library']!,
      title: 'Adult Library Entry',
      isAdult: true,
    );
    app.coverStore.registerCover(
      mediaId: sources['cover']!,
      isAdult: true,
      remoteUrl: 'https://image.tmdb.org/t/p/w500/602.jpg',
    );
    database.createMediaRequest(
      mediaId: sources['request']!,
      title: 'Sibling Adult Request',
      isAdult: true,
      status: RequestStatus.denied,
    );

    for (final entry in pendingBySource.entries) {
      await expectLater(
        () => app.requestService.approveRequest(
          admin: adminSfw,
          serverAllowAdult: true,
          requestId: entry.value.id,
        ),
        throwsA(isA<ForbiddenError>()),
        reason: 'SFW admin must not approve ${entry.key}-ratcheted request',
      );
      final afterDenied = database.getMediaRequestById(entry.value.id)!;
      expect(afterDenied.isAdult, isTrue);
      expect(afterDenied.status, RequestStatus.pending);

      notifiedUrls.clear();
      final approved = await app.requestService.approveRequest(
        admin: adminAdult,
        serverAllowAdult: true,
        requestId: entry.value.id,
      );
      expect(approved['isAdult'], isTrue);
      expect(approved['fulfillmentInstanceId'], 'radarr-adult');
      expect(notifiedUrls, const <String>['https://hooks.example.com/adult']);
    }

    // R3-L1: GET /api/v1/discover/<type>/<provider>/<id> returns 403 to SFW users
    // when locally marked adult (library_items, media_requests, or coverStore),
    // and returns isAdult: true to adult users even when upstream reports adult: false.
    const discoverLibAdultId = CanonicalMediaId(
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      externalId: '701',
    );
    const discoverReqAdultId = CanonicalMediaId(
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      externalId: '702',
    );
    const discoverCoverAdultId = CanonicalMediaId(
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      externalId: '703',
    );
    database
      ..upsertLibraryItem(
        id: discoverLibAdultId,
        title: 'Lib Adult',
        isAdult: true,
      )
      ..createMediaRequest(
        mediaId: discoverReqAdultId,
        title: 'Req Adult',
        isAdult: true,
        status: RequestStatus.denied,
      );
    app.coverStore.registerCover(
      mediaId: discoverCoverAdultId,
      isAdult: true,
      remoteUrl: 'https://image.tmdb.org/t/p/w500/703.jpg',
    );

    for (final externalId in const <String>['701', '702', '703']) {
      final sfwDetail = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'http://localhost:8080/api/v1/discover/movie/tmdb/$externalId',
          ),
          headers: <String, String>{'x-api-key': memberSfwKey},
        ),
      );
      expect(
        sfwDetail.statusCode,
        403,
        reason: 'SFW user must get 403 on locally adult item $externalId',
      );

      final adultDetail = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'http://localhost:8080/api/v1/discover/movie/tmdb/$externalId',
          ),
          headers: <String, String>{'x-api-key': adminAdultKey},
        ),
      );
      expect(adultDetail.statusCode, 200);
      final adultJson =
          jsonDecode(await adultDetail.readAsString()) as Map<String, Object?>;
      expect(adultJson['isAdult'], isTrue);
    }

    // Discover, Search, and Browse also filter locally ratcheted items for SFW users.
    final sfwDiscoverResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8080/api/v1/discover?mediaType=movie'),
        headers: <String, String>{'x-api-key': memberSfwKey},
      ),
    );
    expect(sfwDiscoverResp.statusCode, 200);
    final sfwDiscoverItems =
        (jsonDecode(await sfwDiscoverResp.readAsString())
                as Map<String, Object?>)['items']
            as List;
    expect(
      sfwDiscoverItems.map((entry) => (entry as Map)['externalId']),
      const <String>['704'],
    );

    final sfwSearchResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8080/api/v1/search?query=Discovery'),
        headers: <String, String>{'x-api-key': memberSfwKey},
      ),
    );
    expect(sfwSearchResp.statusCode, 200);
    final sfwSearchItems =
        (jsonDecode(await sfwSearchResp.readAsString())
                as Map<String, Object?>)['items']
            as List;
    expect(
      sfwSearchItems.map((entry) => (entry as Map)['externalId']),
      const <String>['704'],
    );
  });

  test('Round 4 regressions: R4-H1 library sync/read ratchet, R4-M1 request lifecycle ratchet & notification isolation, R4-M2 release search & invalid mediaType, R4-M3 webhook local ratchet, R4-L1 Retail purchases ratchet', () async {
    final now = DateTime.utc(2026, 12, 23, 22, 0);
    final notifiedUrls = <String>[];
    final mockNotifications = MockClient((request) async {
      notifiedUrls.add(request.url.toString());
      return http.Response('{"ok":true}', 200);
    });
    final mockInternal = MockClient((request) async {
      final host = request.url.host;
      final path = request.url.path;
      if (host == 'inkarr-general' && path == '/api/v1/library') {
        return http.Response(
          jsonEncode(<Map<String, Object?>>[
            <String, Object?>{
              'providerId': store.key,
              'externalId': 'RJ810001',
              'title': 'Synced Ratcheted Manga',
              'isAdult': false,
              'canonicalIds': <String, String>{store.key: 'RJ810001'},
              'updatedAt': '2026-12-23T22:00:00Z',
            },
          ]),
          200,
        );
      }
      if (host == 'inkarr-general' && path == '/api/v1/releases/search') {
        return http.Response(jsonEncode(<Object?>[]), 200);
      }
      if (host == 'phonarr-general' && path == '/api/v1/releases/search') {
        return http.Response(jsonEncode(<Object?>[]), 200);
      }
      return http.Response('not found', 404);
    });
    final mockRetail = await purchaseFixture('purchase_rating');

    final database = UniseerrDatabase.inMemory()
      ..setSetting('allowAdultContent', 'true')
      ..setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw')
      ..setSetting('adultWebhookUrl', 'https://hooks.example.com/adult');
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, allowAdultContent: true),
      database: database,
      internalHttpClient: mockInternal,
      notificationHttpClient: mockNotifications,
      providerHttpClient: mockRetail,
      clock: () => now,
    );
    addTearDown(app.close);

    final adminAdult = database.createInitialAdmin(
      username: 'admin-adult',
      displayName: 'Adult Admin',
      allowAdult: true,
    );
    final adminSfw = database.createUser(
      username: 'admin-sfw',
      displayName: 'SFW Admin',
      role: UserRole.admin,
      allowAdult: false,
    );
    final memberSfw = database.createUser(
      username: 'member-sfw',
      displayName: 'SFW Member',
      role: UserRole.user,
      allowAdult: false,
    );
    final memberAdult = database.createUser(
      username: 'member-adult',
      displayName: 'Adult Member',
      role: UserRole.user,
      allowAdult: true,
    );

    final adminAdultKey =
        app.authService.createPersonalApiKey(
              user: adminAdult,
              name: 'aa',
            )['key']
            as String;
    final adminSfwKey =
        app.authService.createPersonalApiKey(user: adminSfw, name: 'as')['key']
            as String;
    final memberSfwKey =
        app.authService.createPersonalApiKey(user: memberSfw, name: 'ms')['key']
            as String;
    final memberAdultKey =
        app.authService.createPersonalApiKey(
              user: memberAdult,
              name: 'ma',
            )['key']
            as String;

    database
      ..createInstance(
        id: 'inkarr-general',
        kind: ServiceInstanceKind.inkarr,
        name: 'General Inkarr',
        baseUrl: 'http://inkarr-general:8080',
        apiKey: 'i-key',
        webhookSecret: 'hook-general',
        isAdult: false,
        mediaTypes: const <MediaType>[MediaType.manga],
      )
      ..createInstance(
        id: 'phonarr-general',
        kind: ServiceInstanceKind.phonarr,
        name: 'General Phonarr',
        baseUrl: 'http://phonarr-general:8080',
        apiKey: 'p-key',
        isAdult: false,
        mediaTypes: const <MediaType>[MediaType.audio],
      )
      ..createInstance(
        id: 'adult-disabled-audio',
        kind: ServiceInstanceKind.phonarr,
        name: 'Disabled Adult Phonarr',
        baseUrl: 'http://adult-disabled-audio:8080',
        apiKey: 'a-key',
        isAdult: true,
        enabled: false,
        mediaTypes: const <MediaType>[MediaType.audio],
      );

    // R4-H1: Adult request fulfilled by a general instance -> library sync inserts is_adult = 1.
    final r4h1MediaId = CanonicalMediaId(
      mediaType: MediaType.manga,
      providerId: store.key,
      externalId: 'RJ810001',
    );
    database.createMediaRequest(
      mediaId: r4h1MediaId,
      title: 'Adult Request for General Instance',
      isAdult: true,
      requestedByUserId: memberAdult.id,
      status: RequestStatus.submitted,
      fulfillmentInstanceId: 'inkarr-general',
      remoteRequestId: 'remote-r4h1',
    );
    final syncResp = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/library/sync'),
        headers: <String, String>{
          'x-api-key': adminAdultKey,
          'content-type': 'application/json',
        },
        body: '{}',
      ),
    );
    expect(syncResp.statusCode, 200);
    final syncJson =
        jsonDecode(await syncResp.readAsString()) as Map<String, Object?>;
    expect(syncJson['synced'], 1);
    expect(database.getLibraryItem(r4h1MediaId)!.isAdult, isTrue);

    final sfwLibraryResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8080/api/v1/library'),
        headers: <String, String>{'x-api-key': memberSfwKey},
      ),
    );
    expect(sfwLibraryResp.statusCode, 200);
    final sfwLibraryItems =
        (jsonDecode(await sfwLibraryResp.readAsString())
                as Map<String, Object?>)['items']
            as List;
    expect(sfwLibraryItems, isEmpty);

    final sfwExtrasResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8080/api/v1/library/manga/${store.key}/RJ810001/extras',
        ),
        headers: <String, String>{'x-api-key': memberSfwKey},
      ),
    );
    expect(sfwExtrasResp.statusCode, 403);

    final sfwActionResp = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8080/api/v1/library/manga/${store.key}/RJ810001/actions/hydrate',
        ),
        headers: <String, String>{
          'x-api-key': memberSfwKey,
          'content-type': 'application/json',
        },
        body: '{}',
      ),
    );
    expect(sfwActionResp.statusCode, 403);

    // R4-M1 (approve): non-pending/disabled/incompatible target request pointing at adult instance
    // must return 403 (not 409/404/400) to SFW admin and ratchet is_adult = 1.
    final completedAdultTargetReq = database.createMediaRequest(
      mediaId: CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: store.key,
        externalId: 'RJ820001',
      ),
      title: 'Completed With Disabled Incompatible Adult Target',
      isAdult: false,
      requestedByUserId: memberSfw.id,
      status: RequestStatus.available,
      options: const <String, Object?>{
        'targetInstanceId': 'adult-disabled-audio',
      },
    );
    final sfwApproveResp = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8080/api/v1/requests/${completedAdultTargetReq.id}/approve',
        ),
        headers: <String, String>{
          'x-api-key': adminSfwKey,
          'content-type': 'application/json',
        },
        body: '{}',
      ),
    );
    expect(sfwApproveResp.statusCode, 403);
    expect(
      database.getMediaRequestById(completedAdultTargetReq.id)!.isAdult,
      isTrue,
    );

    // R4-M1 (decline & cancel & list): locally adult request blocks SFW decline/cancel,
    // is hidden from SFW listRequests, shows isAdult: true to adult users, and routes
    // decline notifications to adultWebhookUrl (never sfwWebhookUrl).
    final locallyAdultReqMedia = CanonicalMediaId(
      mediaType: MediaType.manga,
      providerId: store.key,
      externalId: 'RJ820002',
    );
    final locallyAdultPending = database.createMediaRequest(
      mediaId: locallyAdultReqMedia,
      title: 'Locally Ratcheted Pending',
      isAdult: false,
      requestedByUserId: memberSfw.id,
      status: RequestStatus.pending,
    );
    app.coverStore.registerCover(
      mediaId: locallyAdultReqMedia,
      isAdult: true,
      remoteUrl: 'https://$coverHost/rj820002.jpg',
    );

    final sfwListResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8080/api/v1/requests'),
        headers: <String, String>{'x-api-key': memberSfwKey},
      ),
    );
    expect(sfwListResp.statusCode, 200);
    final sfwReqItems =
        (jsonDecode(await sfwListResp.readAsString())
                as Map<String, Object?>)['items']
            as List;
    expect(sfwReqItems, isEmpty);

    // Create a second locally-ratcheted pending request to verify adult listRequests emits isAdult: true before write.
    final locallyAdultListMedia = CanonicalMediaId(
      mediaType: MediaType.manga,
      providerId: store.key,
      externalId: 'RJ820003',
    );
    final locallyAdultListPending = database.createMediaRequest(
      mediaId: locallyAdultListMedia,
      title: 'Locally Ratcheted For Adult List',
      isAdult: false,
      requestedByUserId: memberSfw.id,
      status: RequestStatus.pending,
    );
    app.coverStore.registerCover(
      mediaId: locallyAdultListMedia,
      isAdult: true,
      remoteUrl: 'https://$coverHost/rj820003.jpg',
    );

    final adultListResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8080/api/v1/requests'),
        headers: <String, String>{'x-api-key': adminAdultKey},
      ),
    );
    expect(adultListResp.statusCode, 200);
    final adultReqItems =
        (jsonDecode(await adultListResp.readAsString())
                as Map<String, Object?>)['items']
            as List;
    final foundListItem = adultReqItems.cast<Map<String, Object?>>().firstWhere(
      (item) => item['id'] == '${locallyAdultListPending.id}',
    );
    expect(foundListItem['isAdult'], isTrue);

    final sfwCancelResp = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8080/api/v1/requests/${locallyAdultPending.id}/cancel',
        ),
        headers: <String, String>{
          'x-api-key': memberSfwKey,
          'content-type': 'application/json',
        },
        body: '{}',
      ),
    );
    expect(sfwCancelResp.statusCode, 403);

    final sfwDeclineResp = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8080/api/v1/requests/${locallyAdultPending.id}/decline',
        ),
        headers: <String, String>{
          'x-api-key': adminSfwKey,
          'content-type': 'application/json',
        },
        body: '{}',
      ),
    );
    expect(sfwDeclineResp.statusCode, 403);

    notifiedUrls.clear();
    final adultDeclineResp = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8080/api/v1/requests/${locallyAdultPending.id}/decline',
        ),
        headers: <String, String>{
          'x-api-key': adminAdultKey,
          'content-type': 'application/json',
        },
        body: '{}',
      ),
    );
    expect(adultDeclineResp.statusCode, 200);
    expect(notifiedUrls, const <String>['https://hooks.example.com/adult']);

    // R4-M2: GET /api/v1/releases/search with omitted mediaType checks local adult across targetKinds;
    // invalid mediaType returns 400.
    final r4m2MediaId = CanonicalMediaId(
      mediaType: MediaType.audio,
      providerId: store.key,
      externalId: 'RJ777001',
    );
    database.upsertLibraryItem(
      id: r4m2MediaId,
      title: 'Adult Voice Work',
      isAdult: true,
    );
    final sfwReleaseSearch = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8080/api/v1/releases/search?query=foo&providerId=${store.key}&externalId=RJ777001',
        ),
        headers: <String, String>{'x-api-key': memberSfwKey},
      ),
    );
    expect(sfwReleaseSearch.statusCode, 403);

    final invalidMediaTypeSearch = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8080/api/v1/releases/search?query=foo&mediaType=bogus',
        ),
        headers: <String, String>{'x-api-key': memberAdultKey},
      ),
    );
    expect(invalidMediaTypeSearch.statusCode, 400);

    // R4-M3: Inbound fulfillment webhook with isAdult: false on a general instance for
    // locally-adult media ratchets request + library item and notifies adultWebhookUrl only.
    final r4m3MediaId = CanonicalMediaId(
      mediaType: MediaType.manga,
      providerId: store.key,
      externalId: 'RJ830001',
    );
    final webhookTargetReq = database.createMediaRequest(
      mediaId: r4m3MediaId,
      title: 'Webhook Local Ratchet',
      isAdult: false,
      requestedByUserId: memberAdult.id,
      status: RequestStatus.submitted,
      fulfillmentInstanceId: 'inkarr-general',
      remoteRequestId: 'remote-r4m3',
    );
    app.coverStore.registerCover(
      mediaId: r4m3MediaId,
      isAdult: true,
      remoteUrl: 'https://$coverHost/rj830001.jpg',
    );
    notifiedUrls.clear();
    final ts = '${now.millisecondsSinceEpoch ~/ 1000}';
    final hookBody = utf8.encode(
      jsonEncode(<String, Object?>{
        'instanceId': 'inkarr-general',
        'remoteRequestId': 'remote-r4m3',
        'uniseerrRequestId': webhookTargetReq.id,
        'status': 'available',
        'progressPercent': 100.0,
        'stage': 'completed',
        'libraryExternalId': 'RJ830001',
        'isAdult': false,
      }),
    );
    final hookResp = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8080/api/v1/webhooks/fulfillment/inkarr-general',
        ),
        headers: <String, String>{
          'content-type': 'application/json',
          'x-uniseerr-signature': HmacWebhookSigner.sign(
            secret: 'hook-general',
            timestamp: ts,
            body: hookBody,
          ),
          'x-uniseerr-timestamp': ts,
        },
        body: hookBody,
      ),
    );
    expect(hookResp.statusCode, 200);
    expect(database.getMediaRequestById(webhookTargetReq.id)!.isAdult, isTrue);
    expect(database.getLibraryItem(r4m3MediaId)!.isAdult, isTrue);
    expect(notifiedUrls, const <String>['https://hooks.example.com/adult']);

    // R4-L1: GET /api/v1/users/me/providers/${store.key}/purchases hides a /home/ purchased work from SFW users
    // and marks it isAdult: true for adult users when locally ratcheted as adult.
    await app.providerService.sessions
        .store(memberSfw.id, store.key)
        .save(
          parseCookieHeaderOrNetscapeOrJson(
            domain: cookieDomain,
            '__Retail_SID=sfw-test-cookie',
            clock: () => now,
          ),
        );
    await app.providerService.sessions
        .store(memberAdult.id, store.key)
        .save(
          parseCookieHeaderOrNetscapeOrJson(
            domain: cookieDomain,
            '__Retail_SID=adult-test-cookie',
            clock: () => now,
          ),
        );
    database.upsertLibraryItem(
      id: CanonicalMediaId(
        mediaType: MediaType.audio,
        providerId: store.key,
        externalId: 'RJ777002',
      ),
      title: 'Home Work Later Ratcheted',
      isAdult: true,
    );

    final sfwPurchasesResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8080/api/v1/users/me/providers/${store.key}/purchases',
        ),
        headers: <String, String>{'x-api-key': memberSfwKey},
      ),
    );
    expect(sfwPurchasesResp.statusCode, 200);
    final sfwPurchases =
        (jsonDecode(await sfwPurchasesResp.readAsString())
                as Map<String, Object?>)['items']
            as List;
    expect(sfwPurchases, isEmpty);

    final adultPurchasesResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8080/api/v1/users/me/providers/${store.key}/purchases',
        ),
        headers: <String, String>{'x-api-key': memberAdultKey},
      ),
    );
    expect(adultPurchasesResp.statusCode, 200);
    final adultPurchases =
        (jsonDecode(await adultPurchasesResp.readAsString())
                as Map<String, Object?>)['items']
            as List;
    expect(adultPurchases, hasLength(1));
    expect((adultPurchases.single as Map)['isAdult'], isTrue);
  });

  test('Round 5 regressions: R5-L1 cancelRequest ownership order, R5-L2 deleteRule adult policy, R5-L3 canonical coverUrl adult detection', () async {
    final now = DateTime.utc(2026, 12, 23, 22, 0);
    final database = UniseerrDatabase.inMemory()
      ..setSetting('allowAdultContent', 'true');
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, allowAdultContent: true),
      database: database,
      clock: () => now,
    );
    addTearDown(app.close);

    final adminAdult = database.createInitialAdmin(
      username: 'admin-adult',
      displayName: 'Admin Adult',
      allowAdult: true,
    );
    final adminSfw = database.createUser(
      username: 'admin-sfw',
      displayName: 'Admin SFW',
      role: UserRole.admin,
      allowAdult: false,
    );
    final memberAdult = database.createUser(
      username: 'member-adult',
      displayName: 'Member Adult',
      role: UserRole.user,
      allowAdult: true,
      quotaLimit: 20,
    );
    final memberSfw = database.createUser(
      username: 'member-sfw',
      displayName: 'Member SFW',
      role: UserRole.user,
      allowAdult: false,
      quotaLimit: 20,
    );

    final adminAdultKey =
        app.authService.createPersonalApiKey(
              user: adminAdult,
              name: 'aa',
            )['key']
            as String;
    final adminSfwKey =
        app.authService.createPersonalApiKey(user: adminSfw, name: 'as')['key']
            as String;
    final memberAdultKey =
        app.authService.createPersonalApiKey(
              user: memberAdult,
              name: 'ma',
            )['key']
            as String;
    final memberSfwKey =
        app.authService.createPersonalApiKey(user: memberSfw, name: 'ms')['key']
            as String;

    // R5-L1: Regular SFW user cancelling another user's request gets uniform 403 'forbidden'
    // for both SFW and adult-resolving requests, without triggering ratchetRequestAdult.
    final r5l1AdultMedia = CanonicalMediaId(
      mediaType: MediaType.manga,
      providerId: store.key,
      externalId: 'RJ910001',
    );
    final otherAdultReq = database.createMediaRequest(
      mediaId: r5l1AdultMedia,
      title: 'Other User Locally Adult Request',
      isAdult: false,
      requestedByUserId: memberAdult.id,
      status: RequestStatus.pending,
    );
    app.coverStore.registerCover(
      mediaId: r5l1AdultMedia,
      isAdult: true,
      remoteUrl: 'https://$coverHost/rj910001.jpg',
    );
    final otherSfwReq = database.createMediaRequest(
      mediaId: const CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '910002',
      ),
      title: 'Other User SFW Request',
      isAdult: false,
      requestedByUserId: memberAdult.id,
      status: RequestStatus.pending,
    );

    final cancelOtherAdult = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8080/api/v1/requests/${otherAdultReq.id}/cancel',
        ),
        headers: <String, String>{
          'x-api-key': memberSfwKey,
          'content-type': 'application/json',
        },
        body: '{}',
      ),
    );
    final cancelOtherSfw = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8080/api/v1/requests/${otherSfwReq.id}/cancel',
        ),
        headers: <String, String>{
          'x-api-key': memberSfwKey,
          'content-type': 'application/json',
        },
        body: '{}',
      ),
    );
    expect(cancelOtherAdult.statusCode, 403);
    expect(cancelOtherSfw.statusCode, 403);
    final cancelOtherAdultCode =
        ((jsonDecode(await cancelOtherAdult.readAsString())
                    as Map<String, Object?>)['error']
                as Map<String, Object?>)['code']
            as String?;
    final cancelOtherSfwCode =
        ((jsonDecode(await cancelOtherSfw.readAsString())
                    as Map<String, Object?>)['error']
                as Map<String, Object?>)['code']
            as String?;
    expect(cancelOtherAdultCode, 'forbidden');
    expect(cancelOtherSfwCode, 'forbidden');
    expect(cancelOtherAdultCode, cancelOtherSfwCode);
    expect(database.getMediaRequestById(otherAdultReq.id)!.isAdult, isFalse);

    // R5-L2: DELETE /api/v1/watch-rules/<id> checks ownership first for non-admins
    // (uniform 403 'forbidden'), then enforces AdultPolicy for owners/admins.
    final adultRule = database.createWatchRule(
      userId: memberAdult.id,
      name: 'Adult Rule',
      mediaType: MediaType.manga,
      providerId: store.key,
      query: 'test',
      isAdult: true,
      now: now,
    );
    final sfwRule = database.createWatchRule(
      userId: memberAdult.id,
      name: 'SFW Rule',
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      query: 'dune',
      isAdult: false,
      now: now,
    );

    final nonOwnerDeleteAdult = await app.handler(
      shelf.Request(
        'DELETE',
        Uri.parse('http://localhost:8080/api/v1/watch-rules/${adultRule.id}'),
        headers: <String, String>{'x-api-key': memberSfwKey},
      ),
    );
    final nonOwnerDeleteSfw = await app.handler(
      shelf.Request(
        'DELETE',
        Uri.parse('http://localhost:8080/api/v1/watch-rules/${sfwRule.id}'),
        headers: <String, String>{'x-api-key': memberSfwKey},
      ),
    );
    expect(nonOwnerDeleteAdult.statusCode, 403);
    expect(nonOwnerDeleteSfw.statusCode, 403);
    expect(
      ((jsonDecode(await nonOwnerDeleteAdult.readAsString())
              as Map<String, Object?>)['error']
          as Map<String, Object?>)['code'],
      'forbidden',
    );
    expect(
      ((jsonDecode(await nonOwnerDeleteSfw.readAsString())
              as Map<String, Object?>)['error']
          as Map<String, Object?>)['code'],
      'forbidden',
    );

    final sfwAdminDeleteAdult = await app.handler(
      shelf.Request(
        'DELETE',
        Uri.parse('http://localhost:8080/api/v1/watch-rules/${adultRule.id}'),
        headers: <String, String>{'x-api-key': adminSfwKey},
      ),
    );
    expect(sfwAdminDeleteAdult.statusCode, 403);
    expect(
      ((jsonDecode(await sfwAdminDeleteAdult.readAsString())
              as Map<String, Object?>)['error']
          as Map<String, Object?>)['code'],
      'adult_policy_denied',
    );
    expect(database.getWatchRuleById(adultRule.id), isNotNull);

    // Owner whose adult access was revoked also receives 403 on DELETE.
    database.updateUser(memberAdult.id, allowAdult: false);
    final revokedOwnerDelete = await app.handler(
      shelf.Request(
        'DELETE',
        Uri.parse('http://localhost:8080/api/v1/watch-rules/${adultRule.id}'),
        headers: <String, String>{'x-api-key': memberAdultKey},
      ),
    );
    expect(revokedOwnerDelete.statusCode, 403);
    expect(
      ((jsonDecode(await revokedOwnerDelete.readAsString())
              as Map<String, Object?>)['error']
          as Map<String, Object?>)['code'],
      'adult_policy_denied',
    );
    expect(database.getWatchRuleById(adultRule.id), isNotNull);

    // Restore adult access and confirm adult admin can delete.
    database.updateUser(memberAdult.id, allowAdult: true);
    final adultAdminDelete = await app.handler(
      shelf.Request(
        'DELETE',
        Uri.parse('http://localhost:8080/api/v1/watch-rules/${adultRule.id}'),
        headers: <String, String>{'x-api-key': adminAdultKey},
      ),
    );
    expect(adultAdminDelete.statusCode, 204);
    expect(database.getWatchRuleById(adultRule.id), isNull);

    // R5-L3: Canonical coverUrl `/api/v1/covers/manga/${store.key}/<adultId>` is detected as adult
    // in CoverStore.isCoverUrlAdult and POST /api/v1/requests.
    final r5l3AdultMedia = CanonicalMediaId(
      mediaType: MediaType.manga,
      providerId: store.key,
      externalId: 'RJ950001',
    );
    database.upsertLibraryItem(
      id: r5l3AdultMedia,
      title: 'Adult Canonical Cover Target',
      isAdult: true,
    );
    expect(
      app.coverStore.isCoverUrlAdult(
        '/api/v1/covers/manga/${store.key}/RJ950001',
      ),
      isTrue,
    );
    expect(
      app.coverStore.isCoverUrlAdult(
        '/api/v1/covers/manga/${store.key}/RJ950001?size=lg#top',
      ),
      isTrue,
    );
    expect(
      app.coverStore.isCoverUrlAdult('/api/v1/covers/manga/${store.key}/%ZZ'),
      isFalse,
    );

    final sfwCoverReq = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/requests'),
        headers: <String, String>{
          'x-api-key': memberSfwKey,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{
          'mediaType': 'movie',
          'providerId': 'tmdb',
          'externalId': '950002',
          'title': 'Cross Cover Smuggle SFW',
          'isAdult': false,
          'coverUrl': '/api/v1/covers/manga/${store.key}/RJ950001',
        }),
      ),
    );
    expect(sfwCoverReq.statusCode, 403);
    expect(
      ((jsonDecode(await sfwCoverReq.readAsString())
              as Map<String, Object?>)['error']
          as Map<String, Object?>)['code'],
      'adult_policy_denied',
    );

    final adultCoverReq = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/requests'),
        headers: <String, String>{
          'x-api-key': memberAdultKey,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{
          'mediaType': 'movie',
          'providerId': 'tmdb',
          'externalId': '950003',
          'title': 'Cross Cover Smuggle Adult',
          'isAdult': false,
          'coverUrl': '/api/v1/covers/manga/${store.key}/RJ950001',
        }),
      ),
    );
    expect(adultCoverReq.statusCode, 201);
    final adultCoverReqJson =
        jsonDecode(await adultCoverReq.readAsString()) as Map<String, Object?>;
    expect(adultCoverReqJson['isAdult'], isTrue);
  });
}
