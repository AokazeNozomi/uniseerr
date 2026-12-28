import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr/uniseerr.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';

final class _PortalFixture {
  _PortalFixture({
    required this.app,
    required this.database,
    required this.adminAdult,
    required this.adminSfw,
    required this.memberAdult,
    required this.memberSfw,
    required this.adminAdultKey,
    required this.adminSfwKey,
    required this.memberAdultKey,
    required this.memberSfwKey,
    required this.now,
  });

  final UniseerrApp app;
  final UniseerrDatabase database;
  final UserRecord adminAdult;
  final UserRecord adminSfw;
  final UserRecord memberAdult;
  final UserRecord memberSfw;
  final String adminAdultKey;
  final String adminSfwKey;
  final String memberAdultKey;
  final String memberSfwKey;
  final DateTime now;

  Future<shelf.Response> send(
    String method,
    String targetPath, {
    String? apiKey,
    Object? body,
    Map<String, String> headers = const <String, String>{},
  }) async {
    final requestHeaders = <String, String>{
      'x-api-key': ?apiKey,
      if (body != null && !headers.containsKey('content-type'))
        'content-type': 'application/json',
      ...headers,
    };
    final encodedBody = body == null
        ? null
        : (body is String || body is List<int> ? body : jsonEncode(body));
    return app.handler(
      shelf.Request(
        method,
        Uri.parse('http://localhost:8080$targetPath'),
        headers: requestHeaders,
        body: encodedBody,
      ),
    );
  }
}

_PortalFixture _buildPortal({
  required Directory configDir,
  DateTime? now,
  bool allowAdultContent = true,
  bool configureWebhooks = false,
  bool anilistEnabled = true,
  http.Client? internalHttpClient,
  http.Client? notificationHttpClient,
  TmdbClient? tmdbClient,
  AniListClient? anilistClient,
  int memberSfwQuotaLimit = 10,
}) {
  final fixedNow = now ?? DateTime.utc(2026, 12, 23, 22, 0);
  final database = UniseerrDatabase.inMemory()
    ..setSetting('allowAdultContent', allowAdultContent.toString());
  if (configureWebhooks) {
    database
      ..setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw')
      ..setSetting('adultWebhookUrl', 'https://hooks.example.com/adult');
  }
  final app = UniseerrApp.create(
    config: UniseerrConfig(
      configDir: configDir.path,
      allowAdultContent: allowAdultContent,
      anilistEnabled: anilistEnabled,
    ),
    database: database,
    internalHttpClient: internalHttpClient,
    notificationHttpClient: notificationHttpClient,
    tmdbClient: tmdbClient,
    anilistClient: anilistClient,
    clock: () => fixedNow,
  );
  addTearDown(app.close);

  final adminAdult = database.createInitialAdmin(
    username: 'admin-adult',
    displayName: 'Adult Admin',
    allowAdult: true,
    now: fixedNow,
  );
  final adminSfw = database.createUser(
    username: 'admin-sfw',
    displayName: 'SFW Admin',
    role: UserRole.admin,
    allowAdult: false,
    now: fixedNow,
  );
  final memberAdult = database.createUser(
    username: 'member-adult',
    displayName: 'Adult Member',
    role: UserRole.user,
    allowAdult: true,
    now: fixedNow,
  );
  final memberSfw = database.createUser(
    username: 'member-sfw',
    displayName: 'SFW Member',
    role: UserRole.user,
    allowAdult: false,
    quotaLimit: memberSfwQuotaLimit,
    now: fixedNow,
  );
  return _PortalFixture(
    app: app,
    database: database,
    adminAdult: adminAdult,
    adminSfw: adminSfw,
    memberAdult: memberAdult,
    memberSfw: memberSfw,
    adminAdultKey:
        app.authService.createPersonalApiKey(
              user: adminAdult,
              name: 'admin-adult',
            )['key']
            as String,
    adminSfwKey:
        app.authService.createPersonalApiKey(
              user: adminSfw,
              name: 'admin-sfw',
            )['key']
            as String,
    memberAdultKey:
        app.authService.createPersonalApiKey(
              user: memberAdult,
              name: 'member-adult',
            )['key']
            as String,
    memberSfwKey:
        app.authService.createPersonalApiKey(
              user: memberSfw,
              name: 'member-sfw',
            )['key']
            as String,
    now: fixedNow,
  );
}

Map<String, String> _signedWebhookHeaders({
  required String secret,
  required DateTime timestamp,
  required List<int> body,
}) {
  final ts = '${timestamp.millisecondsSinceEpoch ~/ 1000}';
  return <String, String>{
    'content-type': 'application/json',
    'x-uniseerr-signature': HmacWebhookSigner.sign(
      secret: secret,
      timestamp: ts,
      body: body,
    ),
    'x-uniseerr-timestamp': ts,
  };
}

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = createPackageTestTempDir('uniseerr_library_discover_test_');
  });

  group('Library sync RBAC, deduplication, and webhook lifecycle', () {
    test(
      'rejects non-admin sync and deduplicates concurrent syncAll calls',
      () async {
        var radarrSyncCalls = 0;
        final syncCompleter = Completer<void>();
        final portal = _buildPortal(
          configDir: tempDir,
          internalHttpClient: MockClient((request) async {
            if (request.url.host == 'radarr' &&
                request.url.path == '/api/v3/movie') {
              radarrSyncCalls += 1;
              await syncCompleter.future;
              return http.Response('[]', 200);
            }
            return http.Response('not found', 404);
          }),
        );
        portal.database.createInstance(
          id: 'radarr-1',
          kind: ServiceInstanceKind.radarr,
          name: 'Radarr',
          baseUrl: 'http://radarr:7878',
          apiKey: 'r-key',
          mediaTypes: const <MediaType>[MediaType.movie],
        );

        final nonAdminSync = await portal.send(
          'POST',
          '/api/v1/library/sync',
          apiKey: portal.memberSfwKey,
          body: const <String, Object?>{},
        );
        expect(nonAdminSync.statusCode, 403);

        final sync1 = portal.app.librarySyncService.syncAll();
        final sync2 = portal.app.librarySyncService.syncAll();
        syncCompleter.complete();
        final results = await Future.wait(<Future<Map<String, Object?>>>[
          sync1,
          sync2,
        ]);
        expect(radarrSyncCalls, 1);
        expect(results[0]['synced'], results[1]['synced']);
      },
    );

    test('concurrent syncAll preserves playbackUrl, coverRef, and capabilitiesState across sources', () async {
      final portal = _buildPortal(
        configDir: tempDir,
        internalHttpClient: MockClient((request) async {
          if (request.url.host == 'jellyfin' && request.url.path == '/Items') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'Items': <Map<String, Object?>>[
                  <String, Object?>{
                    'Id': 'jf-42',
                    'Name': 'Shared Film',
                    'Type': 'Movie',
                    'ProviderIds': <String, Object?>{'Tmdb': '42'},
                  },
                ],
              }),
              200,
            );
          }
          if (request.url.host == 'radarr' &&
              request.url.path == '/api/v3/movie') {
            return http.Response(
              jsonEncode(<Map<String, Object?>>[
                <String, Object?>{
                  'id': 1,
                  'title': 'Shared Film',
                  'tmdbId': 42,
                  'monitored': true,
                  'hasFile': true,
                },
              ]),
              200,
            );
          }
          return http.Response('[]', 200);
        }),
      );
      portal.database
        ..createInstance(
          id: 'inkarr-seed',
          kind: ServiceInstanceKind.inkarr,
          name: 'Seed Inkarr',
          baseUrl: 'http://inkarr-seed:8080',
          apiKey: 'i-key',
          enabled: false,
        )
        ..createInstance(
          id: 'jellyfin-1',
          kind: ServiceInstanceKind.jellyfin,
          name: 'Jellyfin',
          baseUrl: 'http://jellyfin:8096',
          publicUrl: 'https://watch.example.com',
          apiKey: 'jf-key',
        )
        ..createInstance(
          id: 'radarr-1',
          kind: ServiceInstanceKind.radarr,
          name: 'Radarr',
          baseUrl: 'http://radarr:7878',
          apiKey: 'r-key',
        );

      final movieId = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '42',
      );
      portal.database.upsertLibraryItem(
        id: movieId,
        title: 'Shared Film',
        isAdult: false,
        instanceId: 'inkarr-seed',
        coverRef: '/api/v1/covers/token/keep',
        capabilitiesState: const <String, Object?>{'hydrate': true},
      );

      await portal.app.librarySyncService.syncAll();
      final item = portal.database.getLibraryItem(movieId)!;
      expect(item.instanceId, 'inkarr-seed');
      expect(
        item.playbackUrl,
        'https://watch.example.com/web/index.html#!/details?id=jf-42',
      );
      expect(item.coverRef, '/api/v1/covers/token/keep');
      expect(item.capabilitiesState['hydrate'], isTrue);
    });

    test('rejects disabled instance webhooks, ratchets adult webhooks, and ignores terminal resurrection', () async {
      final portal = _buildPortal(configDir: tempDir);
      portal.database
        ..createInstance(
          id: 'inkarr-active',
          kind: ServiceInstanceKind.inkarr,
          name: 'Inkarr Active',
          baseUrl: 'http://inkarr-active:8080',
          apiKey: 'i-key',
          webhookSecret: 'secret-active',
        )
        ..createInstance(
          id: 'inkarr-disabled',
          kind: ServiceInstanceKind.inkarr,
          name: 'Inkarr Disabled',
          baseUrl: 'http://inkarr-disabled:8080',
          apiKey: 'i-key',
          webhookSecret: 'secret-disabled',
          enabled: false,
        );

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
      final disabledResp = await portal.send(
        'POST',
        '/api/v1/webhooks/fulfillment/inkarr-disabled',
        headers: _signedWebhookHeaders(
          secret: 'secret-disabled',
          timestamp: portal.now,
          body: disabledBody,
        ),
        body: disabledBody,
      );
      expect(disabledResp.statusCode, 401);

      final ratchetReq = portal.database.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: testStore.key,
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
      final adultHookResp = await portal.send(
        'POST',
        '/api/v1/webhooks/fulfillment/inkarr-active',
        headers: _signedWebhookHeaders(
          secret: 'secret-active',
          timestamp: portal.now,
          body: adultHookBody,
        ),
        body: adultHookBody,
      );
      expect(adultHookResp.statusCode, 200);
      expect(
        portal.database.getMediaRequestById(ratchetReq.id)!.isAdult,
        isTrue,
      );

      final cancelledReq = portal.database.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: testStore.key,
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
      final resurrectResp = await portal.send(
        'POST',
        '/api/v1/webhooks/fulfillment/inkarr-active',
        headers: _signedWebhookHeaders(
          secret: 'secret-active',
          timestamp: portal.now,
          body: resurrectBody,
        ),
        body: resurrectBody,
      );
      expect(resurrectResp.statusCode, 200);
      expect(
        portal.database.getMediaRequestById(cancelledReq.id)!.status,
        RequestStatus.cancelled,
      );
      expect(
        portal.database.getLibraryItem(
          CanonicalMediaId(
            mediaType: MediaType.manga,
            providerId: testStore.key,
            externalId: 'RJ444444',
          ),
        ),
        isNull,
      );
    });
  });

  group('Route validation, quota clearing, and extras byte limits', () {
    test('supports queued/declined filters, returns 400 on malformed input, and preserves quota on bad target', () async {
      final portal = _buildPortal(
        configDir: tempDir,
        memberSfwQuotaLimit: 1,
        internalHttpClient: MockClient((request) async {
          if (request.url.host == 'phonarr' &&
              request.url.path == '/api/v1/library/RJ888888/extras/big.bin') {
            return http.Response.bytes(Uint8List(64), 200);
          }
          return http.Response('not found', 404);
        }),
      );
      portal.database
        ..createInstance(
          id: 'inkarr-active',
          kind: ServiceInstanceKind.inkarr,
          name: 'Inkarr Active',
          baseUrl: 'http://inkarr-active:8080',
          apiKey: 'i-key',
          mediaTypes: const <MediaType>[MediaType.manga],
        )
        ..createInstance(
          id: 'inkarr-disabled',
          kind: ServiceInstanceKind.inkarr,
          name: 'Inkarr Disabled',
          baseUrl: 'http://inkarr-disabled:8080',
          apiKey: 'i-key',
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
        )
        ..createMediaRequest(
          mediaId: CanonicalMediaId(
            mediaType: MediaType.movie,
            providerId: 'tmdb',
            externalId: '777',
          ),
          title: 'Declined Movie',
          isAdult: false,
          status: RequestStatus.denied,
        );

      expect(
        (await portal.send(
          'GET',
          '/api/v1/requests?status=queued',
          apiKey: portal.adminAdultKey,
        )).statusCode,
        200,
      );
      final declinedFilter = await portal.send(
        'GET',
        '/api/v1/requests?status=declined',
        apiKey: portal.adminAdultKey,
      );
      expect(declinedFilter.statusCode, 200);
      expect(
        (jsonDecode(await declinedFilter.readAsString())
            as Map<String, Object?>)['items'],
        hasLength(1),
      );

      for (final (method, targetPath, body) in <(String, String, Object?)>[
        ('GET', '/api/v1/requests?status=bogus', null),
        ('GET', '/api/v1/discover/%ZZ/tmdb/1', null),
        (
          'POST',
          '/api/v1/requests',
          <String, Object?>{
            'mediaType': 'bogus',
            'providerId': 'tmdb',
            'externalId': '1',
            'title': 'Bad',
            'isAdult': false,
          },
        ),
        (
          'POST',
          '/api/v1/instances',
          <String, Object?>{
            'kind': 'bogus',
            'name': 'Bad',
            'baseUrl': 'http://bad:8080',
          },
        ),
        (
          'POST',
          '/api/v1/instances',
          <String, Object?>{
            'kind': 'radarr',
            'name': 'Bad URL',
            'baseUrl': 'ftp://bad:8080',
          },
        ),
        (
          'PATCH',
          '/api/v1/users/${portal.memberSfw.id}',
          <String, Object?>{'role': 'superadmin'},
        ),
      ]) {
        final resp = await portal.send(
          method,
          targetPath,
          apiKey: portal.adminAdultKey,
          body: body,
        );
        expect(
          resp.statusCode,
          400,
          reason: 'Expected 400 for $method $targetPath',
        );
      }

      for (final (targetId, expectedStatus) in const <(String, int)>[
        ('missing-id', 404),
        ('inkarr-disabled', 404),
        ('inkarr-active', 400),
      ]) {
        final resp = await portal.send(
          'POST',
          '/api/v1/requests',
          apiKey: portal.memberSfwKey,
          body: <String, Object?>{
            'mediaType': 'movie',
            'providerId': 'tmdb',
            'externalId': '999',
            'title': 'Bad Target',
            'isAdult': false,
            'targetInstanceId': targetId,
          },
        );
        expect(resp.statusCode, expectedStatus);
      }
      expect(portal.app.authService.countUserQuotaUsed(portal.memberSfw), 0);

      final clearQuotaResp = await portal.send(
        'PATCH',
        '/api/v1/users/${portal.memberSfw.id}',
        apiKey: portal.adminAdultKey,
        body: const <String, Object?>{'quotaLimit': null},
      );
      expect(clearQuotaResp.statusCode, 200);
      expect(
        portal.database.getUserById(portal.memberSfw.id)!.quotaLimit,
        isNull,
      );

      portal.database.upsertLibraryItem(
        id: CanonicalMediaId(
          mediaType: MediaType.audio,
          providerId: testStore.key,
          externalId: 'RJ888888',
        ),
        title: 'Oversized Extra',
        isAdult: false,
        instanceId: 'phonarr-1',
      );
      final limitedSyncService = LibrarySyncService(
        database: portal.database,
        integrationService: portal.app.integrationService,
        coverStore: portal.app.coverStore,
        httpClient: portal.app.transports.internalClient,
        maxExtraFileBytes: 16,
      );
      await expectLater(
        () => limitedSyncService.fetchExtraFile(
          mediaId: CanonicalMediaId(
            mediaType: MediaType.audio,
            providerId: testStore.key,
            externalId: 'RJ888888',
          ),
          assetId: 'big.bin',
          serverAllowAdult: true,
          userAllowAdult: true,
        ),
        throwsA(isA<UpstreamError>()),
      );
    });
  });

  group('Options stripping, instance ratcheting, cache invalidation, and browse scoping', () {
    test('strips reserved options keys and ratchets adult policy across coverStore, requests, and instances', () async {
      final notifiedUrls = <String>[];
      final portal = _buildPortal(
        configDir: tempDir,
        configureWebhooks: true,
        internalHttpClient: MockClient((request) async {
          if (request.url.host == 'radarr-1') {
            if (request.url.path == '/api/v3/rootfolder') {
              return http.Response('[{"id":1,"path":"/movies"}]', 200);
            }
            if (request.url.path == '/api/v3/qualityprofile') {
              return http.Response('[{"id":1,"name":"HD"}]', 200);
            }
            if (request.url.path == '/api/v3/movie' &&
                request.method == 'POST') {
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
          return http.Response('not found', 404);
        }),
        notificationHttpClient: MockClient((request) async {
          notifiedUrls.add(request.url.toString());
          return http.Response('ok', 200);
        }),
      );
      portal.database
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
        );

      final createdReq = await portal.app.requestService.createRequest(
        requester: portal.memberSfw,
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
      final storedReq = portal.database.getMediaRequestById(
        int.parse(createdReq['id'] as String),
      )!;
      expect(storedReq.options['coverUrl'], isNull);
      expect(storedReq.options['targetInstanceId'], 'radarr-1');
      expect(storedReq.options['note'], 'Real note');
      expect(storedReq.options['releaseId'], isNull);
      expect(storedReq.options['releaseTitle'], isNull);
      expect(storedReq.options['customFlag'], isTrue);

      final coverAdultId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: testStore.key,
        externalId: 'RJ777001',
      );
      portal.app.coverStore.registerCover(
        mediaId: coverAdultId,
        isAdult: true,
        remoteUrl: 'https://$testCoverHost/adult-cover.jpg',
      );
      await expectLater(
        () => portal.app.requestService.createRequest(
          requester: portal.memberSfw,
          serverAllowAdult: true,
          payload: <String, Object?>{
            'mediaType': 'manga',
            'providerId': testStore.key,
            'externalId': 'RJ777001',
            'title': 'Disguised Work',
            'isAdult': false,
          },
        ),
        throwsA(isA<ForbiddenError>()),
      );
      await expectLater(
        () => portal.app.discoverService.searchReleases(
          query: 'Disguised',
          mediaType: MediaType.manga,
          providerId: testStore.key,
          externalId: 'RJ777001',
          serverAllowAdult: true,
          userAllowAdult: false,
        ),
        throwsA(isA<ForbiddenError>()),
      );

      final requestAdultId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: testStore.key,
        externalId: 'RJ777002',
      );
      portal.database.createMediaRequest(
        mediaId: requestAdultId,
        title: 'Adult Req Only',
        isAdult: true,
        status: RequestStatus.pending,
      );
      await expectLater(
        () => portal.app.discoverService.searchReleases(
          query: 'Adult',
          mediaType: MediaType.manga,
          providerId: testStore.key,
          externalId: 'RJ777002',
          serverAllowAdult: true,
          userAllowAdult: false,
        ),
        throwsA(isA<ForbiddenError>()),
      );

      final badTypeReq = portal.database.createMediaRequest(
        mediaId: CanonicalMediaId(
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
        () => portal.app.requestService.approveRequest(
          admin: portal.adminAdult,
          serverAllowAdult: true,
          requestId: badTypeReq.id,
        ),
        throwsA(isA<ValidationError>()),
      );

      final flippedReq = portal.database.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '502',
        ),
        title: 'Ratcheted Movie',
        isAdult: false,
        status: RequestStatus.pending,
        fulfillmentInstanceId: 'radarr-1',
      );
      portal.database.upsertLibraryItem(
        id: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '503',
        ),
        title: 'Existing Radarr Library Item',
        isAdult: false,
        instanceId: 'radarr-1',
      );
      final discoverCacheKey = jsonEncode(<Object?>[
        'sfw',
        'discover',
        'all',
        1,
      ]);
      portal.app.discoverService.cache.set(
        discoverCacheKey,
        <Map<String, Object?>>[],
      );
      expect(
        (await portal.send(
          'PATCH',
          '/api/v1/instances/radarr-1',
          apiKey: portal.adminAdultKey,
          body: const <String, Object?>{'isAdult': true},
        )).statusCode,
        200,
      );
      expect(portal.app.discoverService.cache.get(discoverCacheKey), isNull);
      expect(
        portal.database
            .getLibraryItem(
              CanonicalMediaId(
                mediaType: MediaType.movie,
                providerId: 'tmdb',
                externalId: '503',
              ),
            )!
            .isAdult,
        isTrue,
      );
      expect(
        portal.database.getMediaRequestById(flippedReq.id)!.isAdult,
        isTrue,
      );

      final optionTargetReq = portal.database.createMediaRequest(
        mediaId: CanonicalMediaId(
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
        () => portal.app.requestService.approveRequest(
          admin: portal.adminSfw,
          serverAllowAdult: true,
          requestId: optionTargetReq.id,
        ),
        throwsA(isA<ForbiddenError>()),
      );
      expect(
        portal.database.getMediaRequestById(optionTargetReq.id)!.status,
        RequestStatus.pending,
      );
      notifiedUrls.clear();
      await portal.app.requestService.approveRequest(
        admin: portal.adminAdult,
        serverAllowAdult: true,
        requestId: optionTargetReq.id,
      );
      expect(notifiedUrls, const <String>['https://hooks.example.com/adult']);
    });

    test('invalidates discover cache on instance CRUD, revokes sessions on disable, and scopes browse queries', () async {
      final portal = _buildPortal(
        configDir: tempDir,
        internalHttpClient: MockClient((request) async {
          if (request.url.host == 'inkarr-sfw' &&
              request.url.path == '/api/v1/catalog/search') {
            if (request.url.queryParameters['providerId'] != 'example') {
              return http.Response('{"items":[]}', 200);
            }
            return http.Response(
              '{"items":[{"providerId":"example","externalId":"book","title":"Hit","contentRating":"safe"}]}',
              200,
            );
          }
          return http.Response('not found', 404);
        }),
        tmdbClient: TmdbClient(
          apiKey: 'tmdb-key',
          httpClient: MockClient(
            (request) async => http.Response(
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
            ),
          ),
        ),
        anilistClient: AniListClient(
          httpClient: MockClient(
            (request) async => http.Response(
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
            ),
          ),
        ),
      );
      portal.database.createInstance(
        id: 'inkarr-sfw',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr SFW',
        baseUrl: 'http://inkarr-sfw:8080',
        apiKey: 'i-sfw',
        mediaTypes: const <MediaType>[MediaType.manga],
      );

      final discoverCacheKey = jsonEncode(<Object?>[
        'sfw',
        'discover',
        'all',
        1,
      ]);
      portal.app.discoverService.cache.set(
        discoverCacheKey,
        <Map<String, Object?>>[],
      );
      expect(
        (await portal.send(
          'POST',
          '/api/v1/instances',
          apiKey: portal.adminAdultKey,
          body: const <String, Object?>{
            'id': 'temp-inst',
            'kind': 'inkarr',
            'name': 'Temp',
            'baseUrl': 'http://temp-inkarr:8080',
          },
        )).statusCode,
        201,
      );
      expect(portal.app.discoverService.cache.get(discoverCacheKey), isNull);

      portal.app.discoverService.cache.set(
        discoverCacheKey,
        <Map<String, Object?>>[],
      );
      expect(
        (await portal.send(
          'DELETE',
          '/api/v1/instances/temp-inst',
          apiKey: portal.adminAdultKey,
        )).statusCode,
        204,
      );
      expect(portal.app.discoverService.cache.get(discoverCacheKey), isNull);

      final tokenHash = sha256Hex('member-session-token');
      portal.database.createSession(
        tokenHash: tokenHash,
        userId: portal.memberSfw.id,
        expiresAt: portal.now.add(const Duration(days: 1)),
        now: portal.now,
      );
      expect(portal.database.getSession(tokenHash, now: portal.now), isNotNull);
      expect(
        (await portal.send(
          'PATCH',
          '/api/v1/users/${portal.memberSfw.id}',
          apiKey: portal.adminAdultKey,
          body: const <String, Object?>{'enabled': false},
        )).statusCode,
        200,
      );
      expect(portal.database.getSession(tokenHash, now: portal.now), isNull);

      final scoped = await portal.app.discoverService.browseCatalog(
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

      final browseResp = await portal.app.discoverService.browseCatalog(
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

      final browseAnimeResp = await portal.app.discoverService.browseCatalog(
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
  });

  group('Local adult ratcheting across library sync, requests, releases, and webhooks', () {
    test('ratchets library sync from adult request and hides extras and actions from SFW users', () async {
      final portal = _buildPortal(
        configDir: tempDir,
        internalHttpClient: MockClient((request) async {
          if (request.url.host == 'inkarr-general' &&
              request.url.path == '/api/v1/library') {
            return http.Response(
              jsonEncode(<Map<String, Object?>>[
                <String, Object?>{
                  'providerId': testStore.key,
                  'externalId': 'RJ810001',
                  'title': 'Synced Ratcheted Manga',
                  'isAdult': false,
                  'canonicalIds': <String, String>{testStore.key: 'RJ810001'},
                  'updatedAt': '2026-12-23T22:00:00Z',
                },
              ]),
              200,
            );
          }
          return http.Response('not found', 404);
        }),
      );
      portal.database.createInstance(
        id: 'inkarr-general',
        kind: ServiceInstanceKind.inkarr,
        name: 'General Inkarr',
        baseUrl: 'http://inkarr-general:8080',
        apiKey: 'i-key',
        isAdult: false,
        mediaTypes: const <MediaType>[MediaType.manga],
      );

      final mediaId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: testStore.key,
        externalId: 'RJ810001',
      );
      portal.database.createMediaRequest(
        mediaId: mediaId,
        title: 'Adult Request for General Instance',
        isAdult: true,
        requestedByUserId: portal.memberAdult.id,
        status: RequestStatus.submitted,
        fulfillmentInstanceId: 'inkarr-general',
        remoteRequestId: 'remote-r4h1',
      );
      final syncResp = await portal.send(
        'POST',
        '/api/v1/library/sync',
        apiKey: portal.adminAdultKey,
        body: const <String, Object?>{},
      );
      expect(syncResp.statusCode, 200);
      expect(portal.database.getLibraryItem(mediaId)!.isAdult, isTrue);

      final sfwLibraryResp = await portal.send(
        'GET',
        '/api/v1/library',
        apiKey: portal.memberSfwKey,
      );
      expect(sfwLibraryResp.statusCode, 200);
      expect(
        (jsonDecode(await sfwLibraryResp.readAsString())
            as Map<String, Object?>)['items'],
        isEmpty,
      );
      expect(
        (await portal.send(
          'GET',
          '/api/v1/library/manga/${testStore.key}/RJ810001/extras',
          apiKey: portal.memberSfwKey,
        )).statusCode,
        403,
      );
      expect(
        (await portal.send(
          'POST',
          '/api/v1/library/manga/${testStore.key}/RJ810001/actions/hydrate',
          apiKey: portal.memberSfwKey,
          body: const <String, Object?>{},
        )).statusCode,
        403,
      );
    });

    test('enforces local adult ratcheting across requests, releases search, and inbound webhooks', () async {
      final notifiedUrls = <String>[];
      final portal = _buildPortal(
        configDir: tempDir,
        configureWebhooks: true,
        internalHttpClient: MockClient(
          (request) async => http.Response('[]', 200),
        ),
        notificationHttpClient: MockClient((request) async {
          notifiedUrls.add(request.url.toString());
          return http.Response('{"ok":true}', 200);
        }),
      );
      portal.database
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

      final completedAdultTargetReq = portal.database.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: testStore.key,
          externalId: 'RJ820001',
        ),
        title: 'Completed With Disabled Incompatible Adult Target',
        isAdult: false,
        requestedByUserId: portal.memberSfw.id,
        status: RequestStatus.available,
        options: const <String, Object?>{
          'targetInstanceId': 'adult-disabled-audio',
        },
      );
      expect(
        (await portal.send(
          'POST',
          '/api/v1/requests/${completedAdultTargetReq.id}/approve',
          apiKey: portal.adminSfwKey,
          body: const <String, Object?>{},
        )).statusCode,
        403,
      );
      expect(
        portal.database
            .getMediaRequestById(completedAdultTargetReq.id)!
            .isAdult,
        isTrue,
      );

      final locallyAdultMedia = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: testStore.key,
        externalId: 'RJ820002',
      );
      final locallyAdultPending = portal.database.createMediaRequest(
        mediaId: locallyAdultMedia,
        title: 'Locally Ratcheted Pending',
        isAdult: false,
        requestedByUserId: portal.memberSfw.id,
        status: RequestStatus.pending,
      );
      portal.app.coverStore.registerCover(
        mediaId: locallyAdultMedia,
        isAdult: true,
        remoteUrl: 'https://$testCoverHost/rj820002.jpg',
      );
      final sfwListResp = await portal.send(
        'GET',
        '/api/v1/requests',
        apiKey: portal.memberSfwKey,
      );
      expect(
        (jsonDecode(await sfwListResp.readAsString())
            as Map<String, Object?>)['items'],
        isEmpty,
      );

      // Second locally-ratcheted pending request verifying adult listRequests
      // emits isAdult: true before write on an un-ratcheted row.
      final locallyAdultListMedia = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: testStore.key,
        externalId: 'RJ820003',
      );
      final locallyAdultListPending = portal.database.createMediaRequest(
        mediaId: locallyAdultListMedia,
        title: 'Locally Ratcheted For Adult List',
        isAdult: false,
        requestedByUserId: portal.memberSfw.id,
        status: RequestStatus.pending,
      );
      portal.app.coverStore.registerCover(
        mediaId: locallyAdultListMedia,
        isAdult: true,
        remoteUrl: 'https://$testCoverHost/rj820003.jpg',
      );

      final adultListResp = await portal.send(
        'GET',
        '/api/v1/requests',
        apiKey: portal.adminAdultKey,
      );
      final adultReqItems =
          (jsonDecode(await adultListResp.readAsString())
                  as Map<String, Object?>)['items']
              as List;
      final foundItem = adultReqItems.cast<Map<String, Object?>>().firstWhere(
        (item) => item['id'] == '${locallyAdultListPending.id}',
      );
      expect(foundItem['isAdult'], isTrue);

      expect(
        (await portal.send(
          'POST',
          '/api/v1/requests/${locallyAdultPending.id}/cancel',
          apiKey: portal.memberSfwKey,
          body: const <String, Object?>{},
        )).statusCode,
        403,
      );
      expect(
        portal.database.getMediaRequestById(locallyAdultPending.id)!.status,
        RequestStatus.pending,
      );
      expect(
        (await portal.send(
          'POST',
          '/api/v1/requests/${locallyAdultPending.id}/decline',
          apiKey: portal.adminSfwKey,
          body: const <String, Object?>{},
        )).statusCode,
        403,
      );
      expect(
        portal.database.getMediaRequestById(locallyAdultPending.id)!.status,
        RequestStatus.pending,
      );
      notifiedUrls.clear();
      expect(
        (await portal.send(
          'POST',
          '/api/v1/requests/${locallyAdultPending.id}/decline',
          apiKey: portal.adminAdultKey,
          body: const <String, Object?>{},
        )).statusCode,
        200,
      );
      expect(notifiedUrls, const <String>['https://hooks.example.com/adult']);

      final voiceMediaId = CanonicalMediaId(
        mediaType: MediaType.audio,
        providerId: testStore.key,
        externalId: 'RJ777001',
      );
      portal.database.upsertLibraryItem(
        id: voiceMediaId,
        title: 'Adult Voice Work',
        isAdult: true,
      );
      expect(
        (await portal.send(
          'GET',
          '/api/v1/releases/search?query=foo&providerId=${testStore.key}&externalId=RJ777001',
          apiKey: portal.memberSfwKey,
        )).statusCode,
        403,
      );
      expect(
        (await portal.send(
          'GET',
          '/api/v1/releases/search?query=foo&mediaType=bogus',
          apiKey: portal.memberAdultKey,
        )).statusCode,
        400,
      );

      final hookMediaId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: testStore.key,
        externalId: 'RJ830001',
      );
      final webhookTargetReq = portal.database.createMediaRequest(
        mediaId: hookMediaId,
        title: 'Webhook Local Ratchet',
        isAdult: false,
        requestedByUserId: portal.memberAdult.id,
        status: RequestStatus.submitted,
        fulfillmentInstanceId: 'inkarr-general',
        remoteRequestId: 'remote-r4m3',
      );
      portal.app.coverStore.registerCover(
        mediaId: hookMediaId,
        isAdult: true,
        remoteUrl: 'https://$testCoverHost/rj830001.jpg',
      );
      notifiedUrls.clear();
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
      expect(
        (await portal.send(
          'POST',
          '/api/v1/webhooks/fulfillment/inkarr-general',
          headers: _signedWebhookHeaders(
            secret: 'hook-general',
            timestamp: portal.now,
            body: hookBody,
          ),
          body: hookBody,
        )).statusCode,
        200,
      );
      expect(
        portal.database.getMediaRequestById(webhookTargetReq.id)!.isAdult,
        isTrue,
      );
      expect(portal.database.getLibraryItem(hookMediaId)!.isAdult, isTrue);
      expect(notifiedUrls, const <String>['https://hooks.example.com/adult']);
    });

    test('rejected approve with adult targetInstanceId override does not ratchet SFW request or media', () async {
      final portal = _buildPortal(configDir: tempDir);
      portal.database.createInstance(
        id: 'radarr-adult',
        kind: ServiceInstanceKind.radarr,
        name: 'Adult Radarr',
        baseUrl: 'http://radarr-adult:7878',
        apiKey: 'ra-key',
        isAdult: true,
        enabled: true,
        mediaTypes: const <MediaType>[MediaType.movie],
      );

      final pendingMedia = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '840001',
      );
      final pendingSfw = portal.database.createMediaRequest(
        mediaId: pendingMedia,
        title: 'Pending SFW Movie',
        isAdult: false,
        requestedByUserId: portal.memberSfw.id,
        status: RequestStatus.pending,
      );
      final pendingResp = await portal.send(
        'POST',
        '/api/v1/requests/${pendingSfw.id}/approve',
        apiKey: portal.adminSfwKey,
        body: const <String, Object?>{'targetInstanceId': 'radarr-adult'},
      );
      expect(pendingResp.statusCode, 403);
      expect(
        ((jsonDecode(await pendingResp.readAsString())
                as Map<String, Object?>)['error']
            as Map<String, Object?>)['code'],
        'adult_policy_denied',
      );
      final reloadedPending = portal.database.getMediaRequestById(
        pendingSfw.id,
      )!;
      expect(reloadedPending.status, RequestStatus.pending);
      expect(reloadedPending.isAdult, isFalse);
      expect(
        portal.app.coverStore.isCanonicalMediaAdult(pendingMedia),
        isFalse,
      );

      final terminalMedia = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '840002',
      );
      final terminalSfw = portal.database.createMediaRequest(
        mediaId: terminalMedia,
        title: 'Available SFW Movie',
        isAdult: false,
        requestedByUserId: portal.memberSfw.id,
        status: RequestStatus.available,
      );
      final terminalResp = await portal.send(
        'POST',
        '/api/v1/requests/${terminalSfw.id}/approve',
        apiKey: portal.adminSfwKey,
        body: const <String, Object?>{'targetInstanceId': 'radarr-adult'},
      );
      expect(terminalResp.statusCode, 409);
      expect(
        portal.database.getMediaRequestById(terminalSfw.id)!.isAdult,
        isFalse,
      );
      expect(
        portal.app.coverStore.isCanonicalMediaAdult(terminalMedia),
        isFalse,
      );
    });
  });

  group('Library pagination and providerId forwarding', () {
    test('GET /api/v1/library paginates with limit/offset, enforces bounds, and counts only visible items', () async {
      final portal = _buildPortal(configDir: tempDir);
      final baseTime = DateTime.utc(2026, 12, 24, 12, 0);
      for (var index = 0; index < 3; index++) {
        portal.database.upsertLibraryItem(
          id: CanonicalMediaId(
            mediaType: MediaType.movie,
            providerId: 'tmdb',
            externalId: 'page-$index',
          ),
          title: 'SFW Movie $index',
          isAdult: false,
          updatedAt: baseTime.add(Duration(minutes: index)),
        );
      }
      portal.database.upsertLibraryItem(
        id: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: 'page-adult',
        ),
        title: 'Adult Movie',
        isAdult: true,
        updatedAt: baseTime.add(const Duration(minutes: 10)),
      );

      final firstPage = await portal.send(
        'GET',
        '/api/v1/library?limit=2&offset=0',
        apiKey: portal.memberSfwKey,
      );
      expect(firstPage.statusCode, 200);
      final firstJson =
          jsonDecode(await firstPage.readAsString()) as Map<String, Object?>;
      expect(firstJson['total'], 3);
      expect(firstJson['limit'], 2);
      expect(firstJson['offset'], 0);
      expect(firstJson['hasMore'], isTrue);
      expect(firstJson['items'] as List, hasLength(2));

      final secondPage = await portal.send(
        'GET',
        '/api/v1/library?limit=2&offset=2',
        apiKey: portal.memberSfwKey,
      );
      expect(secondPage.statusCode, 200);
      final secondJson =
          jsonDecode(await secondPage.readAsString()) as Map<String, Object?>;
      expect(secondJson['total'], 3);
      expect(secondJson['limit'], 2);
      expect(secondJson['offset'], 2);
      expect(secondJson['hasMore'], isFalse);
      expect(secondJson['items'] as List, hasLength(1));

      final adultView = await portal.send(
        'GET',
        '/api/v1/library?limit=10&offset=0',
        apiKey: portal.memberAdultKey,
      );
      expect(adultView.statusCode, 200);
      final adultJson =
          jsonDecode(await adultView.readAsString()) as Map<String, Object?>;
      expect(adultJson['total'], 4);
      expect(adultJson['hasMore'], isFalse);

      for (final badQuery in const <String>[
        'limit=0',
        'limit=201',
        'limit=-1',
        'limit=abc',
        'limit=+2',
        'offset=-1',
        'offset=1.5',
        'offset=abc',
      ]) {
        final badResp = await portal.send(
          'GET',
          '/api/v1/library?$badQuery',
          apiKey: portal.memberSfwKey,
        );
        expect(badResp.statusCode, 400, reason: 'Expected 400 for $badQuery');
      }
    });

    test('excludes unratcheted adult-request and adult-cover items from total and hasMore on first read', () async {
      final portal = _buildPortal(configDir: tempDir);
      final baseTime = DateTime.utc(2026, 12, 24, 14, 0);
      final sfwKept = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: 'adult-check-kept',
      );
      final sfwWithDirectAdultRequest = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: 'adult-check-req-direct',
      );
      final sfwWithServiceAdultRequest = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: 'adult-check-req-svc',
      );
      final sfwWithAdultCoverAfter = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: 'adult-check-cover-after',
      );
      final sfwWithAdultCoverBefore = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: 'adult-check-cover-before',
      );

      for (final (offsetMinutes, id) in <(int, CanonicalMediaId)>[
        (0, sfwKept),
        (1, sfwWithDirectAdultRequest),
        (2, sfwWithServiceAdultRequest),
        (3, sfwWithAdultCoverAfter),
      ]) {
        portal.database.upsertLibraryItem(
          id: id,
          title: 'Item ${id.externalId}',
          isAdult: false,
          updatedAt: baseTime.add(Duration(minutes: offsetMinutes)),
        );
      }

      // Direct DB insert leaves library_items.is_adult = 0; NOT EXISTS must hide it immediately.
      portal.database.createMediaRequest(
        mediaId: sfwWithDirectAdultRequest,
        title: 'Direct Adult Request',
        isAdult: true,
        status: RequestStatus.pending,
      );
      expect(
        portal.database.getLibraryItem(sfwWithDirectAdultRequest)!.isAdult,
        isFalse,
      );

      // RequestService.createRequest eagerly ratchets library_items.is_adult.
      await portal.app.requestService.createRequest(
        requester: portal.memberAdult,
        serverAllowAdult: true,
        payload: <String, Object?>{
          'mediaType': 'movie',
          'providerId': 'tmdb',
          'externalId': sfwWithServiceAdultRequest.externalId,
          'title': 'Service Adult Request',
          'isAdult': true,
        },
      );
      expect(
        portal.database.getLibraryItem(sfwWithServiceAdultRequest)!.isAdult,
        isTrue,
      );

      // CoverStore.registerCover eagerly ratchets existing library_items rows.
      portal.app.coverStore.registerCover(
        mediaId: sfwWithAdultCoverAfter,
        isAdult: true,
        remoteUrl: 'https://$testCoverHost/adult-after.jpg',
      );
      expect(
        portal.database.getLibraryItem(sfwWithAdultCoverAfter)!.isAdult,
        isTrue,
      );

      // Adult cover registered before direct library upsert must still not leak in total/hasMore.
      portal.app.coverStore.registerCover(
        mediaId: sfwWithAdultCoverBefore,
        isAdult: true,
        remoteUrl: 'https://$testCoverHost/adult-before.jpg',
      );
      portal.database.upsertLibraryItem(
        id: sfwWithAdultCoverBefore,
        title: 'Item adult-check-cover-before',
        isAdult: false,
        updatedAt: baseTime.add(const Duration(minutes: 4)),
      );

      final firstResp = await portal.send(
        'GET',
        '/api/v1/library?limit=1&offset=0',
        apiKey: portal.memberSfwKey,
      );
      expect(firstResp.statusCode, 200);
      final firstJson =
          jsonDecode(await firstResp.readAsString()) as Map<String, Object?>;
      expect(firstJson['total'], 1);
      expect(firstJson['hasMore'], isFalse);
      final firstItems = (firstJson['items'] as List)
          .cast<Map<String, Object?>>();
      expect(firstItems.map((item) => item['externalId']), <String>[
        sfwKept.externalId,
      ]);

      final secondResp = await portal.send(
        'GET',
        '/api/v1/library?limit=1&offset=0',
        apiKey: portal.memberSfwKey,
      );
      expect(secondResp.statusCode, 200);
      final secondJson =
          jsonDecode(await secondResp.readAsString()) as Map<String, Object?>;
      expect(secondJson['total'], firstJson['total']);
      expect(secondJson['hasMore'], firstJson['hasMore']);
      expect(
        ((secondJson['items'] as List).cast<Map<String, Object?>>()).map(
          (item) => item['externalId'],
        ),
        <String>[sfwKept.externalId],
      );
    });

    test('paginates deterministically with zero duplicates or skips when updatedAt ties', () async {
      final portal = _buildPortal(configDir: tempDir);
      final sharedTime = DateTime.utc(2026, 12, 24, 15, 0);
      final ids = <CanonicalMediaId>[
        CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: 'b',
        ),
        CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: 'a',
        ),
        CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'anilist',
          externalId: 'c',
        ),
        CanonicalMediaId(
          mediaType: MediaType.anime,
          providerId: 'anilist',
          externalId: 'z',
        ),
        CanonicalMediaId(
          mediaType: MediaType.tv,
          providerId: 'tvdb',
          externalId: '2',
        ),
        CanonicalMediaId(
          mediaType: MediaType.tv,
          providerId: 'tvdb',
          externalId: '1',
        ),
      ];
      for (final id in ids) {
        portal.database.upsertLibraryItem(
          id: id,
          title: 'Tie ${id.key}',
          isAdult: false,
          updatedAt: sharedTime,
        );
      }

      final seenKeys = <String>[];
      final expectedHasMore = <bool>[true, true, false];
      for (var page = 0; page < 3; page++) {
        final resp = await portal.send(
          'GET',
          '/api/v1/library?limit=2&offset=${page * 2}',
          apiKey: portal.memberSfwKey,
        );
        expect(resp.statusCode, 200);
        final json =
            jsonDecode(await resp.readAsString()) as Map<String, Object?>;
        expect(json['total'], 6);
        expect(json['hasMore'], expectedHasMore[page]);
        final pageItems = (json['items'] as List).cast<Map<String, Object?>>();
        expect(pageItems, hasLength(2));
        seenKeys.addAll(pageItems.map((item) => item['id'] as String));
      }

      expect(seenKeys, const <String>[
        'anime:anilist:z',
        'movie:anilist:c',
        'movie:tmdb:a',
        'movie:tmdb:b',
        'tv:tvdb:1',
        'tv:tvdb:2',
      ]);
      expect(seenKeys.toSet(), hasLength(6));
    });

    test('forwards providerId query parameter on runAction, listExtras, and fetchExtraFile', () async {
      final recordedUris = <Uri>[];
      final portal = _buildPortal(
        configDir: tempDir,
        internalHttpClient: MockClient((request) async {
          recordedUris.add(request.url);
          if (request.url.path == '/api/v1/library/ITEM-1/actions') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'ok': true,
                'action': 'hydrate',
                'message': 'queued',
              }),
              200,
            );
          }
          if (request.url.path == '/api/v1/library/ITEM-1/extras') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'items': <Map<String, Object?>>[
                  <String, Object?>{
                    'id': 'cover.png',
                    'title': 'Cover',
                    'kind': 'image',
                  },
                ],
              }),
              200,
            );
          }
          if (request.url.path == '/api/v1/library/ITEM-1/extras/cover.png') {
            return http.Response.bytes(Uint8List.fromList(<int>[1, 2, 3]), 200);
          }
          return http.Response('not found', 404);
        }),
      );
      portal.database
        ..createInstance(
          id: 'inkarr-fwd',
          kind: ServiceInstanceKind.inkarr,
          name: 'Inkarr Forward',
          baseUrl: 'http://inkarr-fwd:8080',
          apiKey: 'fwd-key',
          mediaTypes: const <MediaType>[MediaType.manga],
        )
        ..upsertLibraryItem(
          id: CanonicalMediaId(
            mediaType: MediaType.manga,
            providerId: 'custom-store',
            externalId: 'ITEM-1',
          ),
          title: 'Forwarded Manga',
          isAdult: false,
          instanceId: 'inkarr-fwd',
        );

      final actionResp = await portal.send(
        'POST',
        '/api/v1/library/manga/custom-store/ITEM-1/actions/hydrate',
        apiKey: portal.memberSfwKey,
        body: const <String, Object?>{},
      );
      expect(actionResp.statusCode, 200);

      final extrasResp = await portal.send(
        'GET',
        '/api/v1/library/manga/custom-store/ITEM-1/extras',
        apiKey: portal.memberSfwKey,
      );
      expect(extrasResp.statusCode, 200);

      final fileResp = await portal.send(
        'GET',
        '/api/v1/library/manga/custom-store/ITEM-1/extras/file?id=cover.png',
        apiKey: portal.memberSfwKey,
      );
      expect(fileResp.statusCode, 200);

      expect(recordedUris, hasLength(3));
      expect(recordedUris[0].path, '/api/v1/library/ITEM-1/actions');
      expect(recordedUris[0].queryParameters['providerId'], 'custom-store');
      expect(recordedUris[1].path, '/api/v1/library/ITEM-1/extras');
      expect(recordedUris[1].queryParameters['providerId'], 'custom-store');
      expect(recordedUris[2].path, '/api/v1/library/ITEM-1/extras/cover.png');
      expect(recordedUris[2].queryParameters['providerId'], 'custom-store');
    });

    test('derives Fulfillment capabilities from system status and item state, normalizes Phonarr actions and LRC modes, and proxies nested extras safely', () async {
      final upstreamCalls = <({String method, Uri uri, String body})>[];
      final portal = _buildPortal(
        configDir: tempDir,
        internalHttpClient: MockClient((request) async {
          upstreamCalls.add((
            method: request.method,
            uri: request.url,
            body: request.body,
          ));
          final host = request.url.host;
          final urlPath = request.url.path;
          if (host == 'inkarr-real' && urlPath == '/api/v1/system/status') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'appName': 'Inkarr',
                'version': '0.4.0',
                'mediaType': 'manga',
                'capabilities': <String>[
                  'catalog',
                  'requests',
                  'library',
                  'hydrate',
                ],
                'providers': const <Object?>[],
              }),
              200,
            );
          }
          if (host == 'inkarr-real' && urlPath == '/api/v1/library') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'items': <Map<String, Object?>>[
                  <String, Object?>{
                    'externalId': 'M-1',
                    'providerId': 'anilist',
                    'canonicalIds': <String, String>{'anilist': 'M-1'},
                    'title': 'Real Inkarr Manga',
                    'isAdult': false,
                    'capabilitiesState': <String, Object?>{
                      'hasComicInfo': true,
                      'format': 'cbz',
                      'pageCount': 42,
                      'chapterCount': 1,
                    },
                    'updatedAt': '2026-12-27T00:00:00.000000Z',
                  },
                ],
              }),
              200,
            );
          }
          if (host == 'phonarr-real' && urlPath == '/api/v1/system/status') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'appName': 'Phonarr',
                'version': '0.4.0',
                'mediaType': 'asmr',
                'capabilities': <String>[
                  'catalog',
                  'requests',
                  'library',
                  'extras_cbz',
                  'subtitles',
                  'lrc_modes',
                ],
                'providers': const <Object?>[],
              }),
              200,
            );
          }
          if (host == 'phonarr-real' && urlPath == '/api/v1/library') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'items': <Map<String, Object?>>[
                  <String, Object?>{
                    'externalId': 'A-1',
                    'providerId': 'asmr-200',
                    'canonicalIds': <String, String>{'asmr-200': 'A-1'},
                    'title': 'Real Phonarr With Extras',
                    'isAdult': false,
                    'capabilitiesState': <String, Object?>{
                      'trackCount': 5,
                      'hasScripts': true,
                      'hasExtras': true,
                      'extrasCount': 2,
                      'lrcMode': 'en-only',
                      'subtitlesStatus': 'idle',
                    },
                    'updatedAt': '2026-12-27T00:00:00.000000Z',
                  },
                  <String, Object?>{
                    'externalId': 'A-2',
                    'providerId': 'asmr-200',
                    'canonicalIds': <String, String>{'asmr-200': 'A-2'},
                    'title': 'Real Phonarr No Extras',
                    'isAdult': false,
                    'capabilitiesState': <String, Object?>{
                      'trackCount': 2,
                      'hasScripts': false,
                      'hasExtras': false,
                      'extrasCount': 0,
                    },
                    'updatedAt': '2026-12-27T00:00:00.000000Z',
                  },
                ],
              }),
              200,
            );
          }
          if (host == 'phonarr-real' &&
              urlPath == '/api/v1/library/A-1/actions') {
            final payload = jsonDecode(request.body) as Map<String, Object?>;
            final action = payload['action'];
            if (action == 'generate_subtitles') {
              return http.Response(
                jsonEncode(<String, Object?>{
                  'ok': true,
                  'message': 'queued',
                  'data': <String, Object?>{'status': 'queued'},
                }),
                200,
              );
            }
            if (action == 'set_lrc_mode') {
              return http.Response(
                jsonEncode(<String, Object?>{
                  'ok': true,
                  'message': 'updated',
                  'data': <String, Object?>{'ok': true},
                }),
                200,
              );
            }
            return http.Response(
              jsonEncode(<String, Object?>{
                'error': <String, Object?>{
                  'code': 'validation_error',
                  'message': 'Unsupported library action "$action".',
                },
              }),
              400,
            );
          }
          if (host == 'phonarr-real' &&
              urlPath == '/api/v1/library/A-1/extras') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'items': <Map<String, Object?>>[
                  <String, Object?>{
                    'relativePath': 'booklet/01.jpg',
                    'name': '01.jpg',
                    'sizeBytes': 12,
                    'isRasterImage': true,
                    'contentType': 'image/jpeg',
                  },
                  <String, Object?>{
                    'relativePath': 'notes.svg',
                    'name': 'notes.svg',
                    'sizeBytes': 24,
                    'isRasterImage': false,
                    'contentType': 'application/octet-stream',
                  },
                  <String, Object?>{
                    'relativePath': '../escape.jpg',
                    'name': 'escape.jpg',
                    'sizeBytes': 10,
                    'isRasterImage': true,
                    'contentType': 'image/jpeg',
                  },
                ],
              }),
              200,
            );
          }
          if (host == 'phonarr-real' &&
              urlPath == '/api/v1/library/A-1/extras/booklet/01.jpg') {
            return http.Response.bytes(
              Uint8List.fromList(<int>[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]),
              200,
            );
          }
          return http.Response('unexpected $host $urlPath', 404);
        }),
      );
      portal.database
        ..createInstance(
          id: 'inkarr-real',
          kind: ServiceInstanceKind.inkarr,
          name: 'Inkarr Real',
          baseUrl: 'http://inkarr-real:8092',
          apiKey: 'ink-key',
          mediaTypes: const <MediaType>[MediaType.manga],
        )
        ..createInstance(
          id: 'phonarr-real',
          kind: ServiceInstanceKind.phonarr,
          name: 'Phonarr Real',
          baseUrl: 'http://phonarr-real:8090',
          apiKey: 'pho-key',
          mediaTypes: const <MediaType>[MediaType.audio],
        );

      expect(
        (await portal.send(
          'POST',
          '/api/v1/library/sync',
          apiKey: portal.adminAdultKey,
          body: const <String, Object?>{},
        )).statusCode,
        200,
      );

      final libResp = await portal.send(
        'GET',
        '/api/v1/library',
        apiKey: portal.memberSfwKey,
      );
      expect(libResp.statusCode, 200);
      final items =
          ((jsonDecode(await libResp.readAsString())
                      as Map<String, Object?>)['items']
                  as List<Object?>)
              .cast<Map<String, Object?>>();
      final byId = <String, Map<String, Object?>>{
        for (final item in items) item['id'] as String: item,
      };
      expect(
        (byId['manga:anilist:M-1']!['capabilities']
            as Map<String, Object?>)['hydrate'],
        isTrue,
      );
      final a1 = byId['audio:asmr-200:A-1']!;
      expect(a1['lrcMode'], 'en-only');
      expect(a1['capabilities'], <String, Object?>{
        'generateSubtitles': true,
        'lrcToggle': true,
        'extrasGallery': true,
      });
      final a2 = byId['audio:asmr-200:A-2']!;
      expect(a2['capabilities'], <String, Object?>{
        'generateSubtitles': true,
        'lrcToggle': true,
        'extrasGallery': false,
      });

      // Composite /subtitles -> generate_subtitles
      final subsResp = await portal.send(
        'POST',
        '/api/v1/library/${Uri.encodeComponent('audio:asmr-200:A-1')}/subtitles',
        apiKey: portal.memberSfwKey,
        body: const <String, Object?>{},
      );
      expect(subsResp.statusCode, 200);
      final subsCall = upstreamCalls.last;
      expect(subsCall.uri.path, '/api/v1/library/A-1/actions');
      expect(subsCall.uri.queryParameters['providerId'], 'asmr-200');
      expect(
        (jsonDecode(subsCall.body) as Map<String, Object?>)['action'],
        'generate_subtitles',
      );
      expect(
        portal.database
            .getLibraryItem(
              CanonicalMediaId(
                mediaType: MediaType.audio,
                providerId: 'asmr-200',
                externalId: 'A-1',
              ),
            )!
            .capabilitiesState['subtitlesStatus'],
        'queued',
      );

      // Composite /lrc rejects invalid mode before upstream HTTP.
      final callsBeforeInvalid = upstreamCalls.length;
      final badLrcResp = await portal.send(
        'POST',
        '/api/v1/library/${Uri.encodeComponent('audio:asmr-200:A-1')}/lrc',
        apiKey: portal.memberSfwKey,
        body: const <String, Object?>{'mode': 'bogus'},
      );
      expect(badLrcResp.statusCode, 400);
      expect(upstreamCalls.length, callsBeforeInvalid);

      // Composite /lrc normalizes legacy 'en' -> 'en-only' and persists 'bilingual'.
      final lrcEnResp = await portal.send(
        'POST',
        '/api/v1/library/${Uri.encodeComponent('audio:asmr-200:A-1')}/lrc',
        apiKey: portal.memberSfwKey,
        body: const <String, Object?>{'mode': 'en'},
      );
      expect(lrcEnResp.statusCode, 200);
      final lrcEnBody =
          jsonDecode(upstreamCalls.last.body) as Map<String, Object?>;
      expect(lrcEnBody['action'], 'set_lrc_mode');
      expect(
        (lrcEnBody['parameters'] as Map<String, Object?>)['lrcMode'],
        'en-only',
      );
      expect(
        (lrcEnBody['parameters'] as Map<String, Object?>).containsKey('mode'),
        isFalse,
      );

      final lrcBiResp = await portal.send(
        'POST',
        '/api/v1/library/${Uri.encodeComponent('audio:asmr-200:A-1')}/lrc',
        apiKey: portal.memberSfwKey,
        body: const <String, Object?>{'lrcMode': 'bilingual'},
      );
      expect(lrcBiResp.statusCode, 200);
      expect(
        portal.database
            .getLibraryItem(
              CanonicalMediaId(
                mediaType: MediaType.audio,
                providerId: 'asmr-200',
                externalId: 'A-1',
              ),
            )!
            .capabilitiesState['lrcMode'],
        'bilingual',
      );

      // Extras listing parses Phonarr ExtraFileEntry and drops traversal paths.
      final extrasResp = await portal.send(
        'GET',
        '/api/v1/library/${Uri.encodeComponent('audio:asmr-200:A-1')}/extras',
        apiKey: portal.memberSfwKey,
      );
      expect(extrasResp.statusCode, 200);
      final extraItems =
          ((jsonDecode(await extrasResp.readAsString())
                      as Map<String, Object?>)['items']
                  as List<Object?>)
              .cast<Map<String, Object?>>();
      expect(extraItems, hasLength(2));
      expect(extraItems[0]['id'], 'booklet/01.jpg');
      expect(extraItems[0]['title'], '01.jpg');
      expect(extraItems[0]['kind'], 'image');
      expect(extraItems[0]['mimeType'], 'image/jpeg');
      expect(extraItems[0]['sizeBytes'], 12);
      expect(extraItems[1]['id'], 'notes.svg');
      expect(extraItems[1]['kind'], 'file');

      // Nested extra proxy hits /extras/booklet/01.jpg and sets inline filename="01.jpg".
      final nestedFileResp = await portal.send(
        'GET',
        '/api/v1/library/${Uri.encodeComponent('audio:asmr-200:A-1')}/extras/file?id=booklet%2F01.jpg',
        apiKey: portal.memberSfwKey,
      );
      expect(nestedFileResp.statusCode, 200);
      expect(nestedFileResp.headers['content-type'], 'image/jpeg');
      expect(
        nestedFileResp.headers['content-disposition'],
        'inline; filename="01.jpg"',
      );
      expect(
        upstreamCalls.last.uri.path,
        '/api/v1/library/A-1/extras/booklet/01.jpg',
      );
      expect(upstreamCalls.last.uri.queryParameters['providerId'], 'asmr-200');

      // Traversal & malformed extra asset identifiers return 400.
      for (final badId in const <String>[
        '../x',
        'a//b',
        r'a\b',
        '/abs',
        'a/.',
        'a/',
      ]) {
        final badResp = await portal.send(
          'GET',
          '/api/v1/library/${Uri.encodeComponent('audio:asmr-200:A-1')}/extras/file?id=${Uri.encodeQueryComponent(badId)}',
          apiKey: portal.memberSfwKey,
        );
        expect(badResp.statusCode, 400, reason: 'Expected 400 for id="$badId"');
      }
    });

    test('syncs Inkarr library coverUrl and coverRef into CoverStore and proxies with x-api-key and AdultPolicy', () async {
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
        0x00,
        0x0D,
      ]);
      final seenRequests = <http.Request>[];
      final portal = _buildPortal(
        configDir: tempDir,
        internalHttpClient: MockClient((http.Request request) async {
          seenRequests.add(request);
          if (request.url.host == 'inkarr-cover' &&
              request.url.path == '/api/v1/system/status') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'appName': 'Inkarr',
                'version': '0.5.0',
                'mediaType': 'manga',
                'capabilities': <String>['library', 'hydrate'],
                'providers': <Object>[],
              }),
              200,
            );
          }
          if (request.url.host == 'inkarr-cover' &&
              request.url.path == '/api/v1/library') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'items': <Map<String, Object?>>[
                  <String, Object?>{
                    'externalId': 'sfw-work',
                    'providerId': 'local',
                    'canonicalIds': <String, String>{'local': 'sfw-work'},
                    'title': 'SFW Cover Manga',
                    'isAdult': false,
                    'coverUrl':
                        '/api/v1/library/sfw-work/cover?providerId=local',
                    'capabilitiesState': <String, Object?>{},
                    'updatedAt': '2026-12-28T00:00:00Z',
                  },
                  <String, Object?>{
                    'externalId': 'adult-work',
                    'providerId': 'local',
                    'canonicalIds': <String, String>{'local': 'adult-work'},
                    'title': 'Adult Ref Manga',
                    'isAdult': true,
                    'coverRef': 'a' * 64,
                    'coverUrl':
                        '/api/v1/library/adult-work/cover?providerId=local',
                    'capabilitiesState': <String, Object?>{},
                    'updatedAt': '2026-12-28T00:00:00Z',
                  },
                ],
              }),
              200,
            );
          }
          if (request.url.host == 'inkarr-cover' &&
              request.url.path == '/api/v1/library/sfw-work/cover' &&
              request.headers['x-api-key'] == 'inkarr-cover-secret') {
            return http.Response.bytes(
              pngBytes,
              200,
              headers: <String, String>{'content-type': 'image/png'},
            );
          }
          if (request.url.host == 'inkarr-cover' &&
              request.url.path == '/api/v1/catalog/cover' &&
              request.url.queryParameters['ref'] == 'a' * 64 &&
              request.headers['x-api-key'] == 'inkarr-cover-secret') {
            return http.Response.bytes(
              pngBytes,
              200,
              headers: <String, String>{'content-type': 'image/png'},
            );
          }
          return http.Response('unexpected ${request.url}', 404);
        }),
      );
      portal.database.createInstance(
        id: 'inkarr-cover-1',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr Cover',
        baseUrl: 'http://inkarr-cover:8092',
        apiKey: 'inkarr-cover-secret',
        mediaTypes: const <MediaType>[MediaType.manga],
      );

      final syncResult = await portal.app.librarySyncService.syncAll();
      expect(syncResult['synced'], 2);

      final sfwItem = portal.database.getLibraryItem(
        CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'local',
          externalId: 'sfw-work',
        ),
      )!;
      final adultItem = portal.database.getLibraryItem(
        CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'local',
          externalId: 'adult-work',
        ),
      )!;
      expect(sfwItem.coverRef, startsWith('/api/v1/covers/token/'));
      expect(adultItem.coverRef, startsWith('/api/v1/covers/token/'));

      // SFW user receives proxied Inkarr library cover with x-api-key header.
      final sfwCoverResp = await portal.send(
        'GET',
        sfwItem.coverRef!,
        apiKey: portal.memberSfwKey,
      );
      expect(sfwCoverResp.statusCode, 200);
      expect(sfwCoverResp.headers['content-type'], 'image/png');
      expect(await sfwCoverResp.read().expand((c) => c).toList(), pngBytes);

      // SFW user is blocked from adult coverRef token.
      final deniedAdultResp = await portal.send(
        'GET',
        adultItem.coverRef!,
        apiKey: portal.memberSfwKey,
      );
      expect(deniedAdultResp.statusCode, 403);

      // Adult admin receives proxied adult coverRef via fulfillmentCoverRef.
      final adultCoverResp = await portal.send(
        'GET',
        adultItem.coverRef!,
        apiKey: portal.adminAdultKey,
      );
      expect(adultCoverResp.statusCode, 200);
      expect(adultCoverResp.headers['content-type'], 'image/png');
      expect(
        seenRequests.any(
          (req) =>
              req.url.path == '/api/v1/library/sfw-work/cover' &&
              req.headers['x-api-key'] == 'inkarr-cover-secret',
        ),
        isTrue,
      );
      expect(
        seenRequests.any(
          (req) =>
              req.url.path == '/api/v1/catalog/cover' &&
              req.url.queryParameters['ref'] == 'a' * 64 &&
              req.headers['x-api-key'] == 'inkarr-cover-secret',
        ),
        isTrue,
      );
    });
  });
}
