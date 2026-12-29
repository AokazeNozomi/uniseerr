import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr/src/routes/discover_routes.dart';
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
  String? tmdbApiKey,
  http.Client? internalHttpClient,
  http.Client? notificationHttpClient,
  http.Client? metadataHttpClient,
  int memberSfwQuotaLimit = 10,
}) {
  final fixedNow = now ?? DateTime.utc(2026, 12, 23, 22, 0);
  final database = UniseerrDatabase.inMemory()
    ..settings.set('allowAdultContent', allowAdultContent.toString());
  if (configureWebhooks) {
    database
      ..settings.set('sfwWebhookUrl', 'https://hooks.example.com/sfw')
      ..settings.set('adultWebhookUrl', 'https://hooks.example.com/adult');
  }
  final app = UniseerrApp.create(
    config: UniseerrConfig(
      configDir: configDir.path,
      allowAdultContent: allowAdultContent,
      tmdbApiKey: tmdbApiKey,
      anilistEnabled: anilistEnabled,
    ),
    database: database,
    internalHttpClient: internalHttpClient,
    notificationHttpClient: notificationHttpClient,
    metadataHttpClient: metadataHttpClient,
    clock: () => fixedNow,
  );
  addTearDown(app.close);

  final adminAdult = database.users.createInitialAdmin(
    username: 'admin-adult',
    displayName: 'Adult Admin',
    allowAdult: true,
    now: fixedNow,
  );
  final adminSfw = database.users.createUser(
    username: 'admin-sfw',
    displayName: 'SFW Admin',
    role: UserRole.admin,
    allowAdult: false,
    now: fixedNow,
  );
  final memberAdult = database.users.createUser(
    username: 'member-adult',
    displayName: 'Adult Member',
    role: UserRole.user,
    allowAdult: true,
    now: fixedNow,
  );
  final memberSfw = database.users.createUser(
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
        var jellyfinSyncCalls = 0;
        final syncCompleter = Completer<void>();
        final portal = _buildPortal(
          configDir: tempDir,
          internalHttpClient: MockClient((request) async {
            if (request.url.host == 'jellyfin' &&
                request.url.path == '/Items') {
              jellyfinSyncCalls += 1;
              await syncCompleter.future;
              return http.Response('{"Items":[]}', 200);
            }
            return http.Response('not found', 404);
          }),
        );
        portal.database.instances.createInstance(
          id: 'jellyfin-1',
          kind: ServiceInstanceKind.jellyfin,
          name: 'Jellyfin',
          baseUrl: 'http://jellyfin:8096',
          apiKey: 'jf-key',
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
        expect(jellyfinSyncCalls, 1);
        expect(results[0]['synced'], results[1]['synced']);
      },
    );

    test('concurrent syncAll preserves playbackUrl, coverRef, and capabilitiesState across sources', () async {
      var radarrCalls = 0;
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
          if (request.url.host == 'radarr') {
            radarrCalls += 1;
            return http.Response('unexpected', 500);
          }
          return http.Response('[]', 200);
        }),
      );
      portal.database
        ..instances.createInstance(
          id: 'inkarr-seed',
          kind: ServiceInstanceKind.inkarr,
          name: 'Seed Inkarr',
          baseUrl: 'http://inkarr-seed:8080',
          apiKey: 'i-key',
          enabled: false,
        )
        ..instances.createInstance(
          id: 'jellyfin-1',
          kind: ServiceInstanceKind.jellyfin,
          name: 'Jellyfin',
          baseUrl: 'http://jellyfin:8096',
          publicUrl: 'https://watch.example.com',
          apiKey: 'jf-key',
        )
        ..instances.createInstance(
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
      portal.database.library.upsertLibraryItem(
        id: movieId,
        title: 'Shared Film',
        isAdult: false,
        instanceId: 'inkarr-seed',
        coverRef: '/api/v1/covers/token/keep',
        capabilitiesState: const <String, Object?>{'hydrate': true},
      );

      await portal.app.librarySyncService.syncAll();
      expect(radarrCalls, 0);
      final item = portal.database.library.getLibraryItem(movieId)!;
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
        ..instances.createInstance(
          id: 'inkarr-active',
          kind: ServiceInstanceKind.inkarr,
          name: 'Inkarr Active',
          baseUrl: 'http://inkarr-active:8080',
          apiKey: 'i-key',
          webhookSecret: 'secret-active',
        )
        ..instances.createInstance(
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

      final ratchetReq = portal.database.requests.createMediaRequest(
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
        portal.database.requests.getMediaRequestById(ratchetReq.id)!.isAdult,
        isTrue,
      );

      final cancelledReq = portal.database.requests.createMediaRequest(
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
        portal.database.requests.getMediaRequestById(cancelledReq.id)!.status,
        RequestStatus.cancelled,
      );
      expect(
        portal.database.library.getLibraryItem(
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
        ..instances.createInstance(
          id: 'inkarr-active',
          kind: ServiceInstanceKind.inkarr,
          name: 'Inkarr Active',
          baseUrl: 'http://inkarr-active:8080',
          apiKey: 'i-key',
          mediaTypes: const <MediaType>[MediaType.manga],
        )
        ..instances.createInstance(
          id: 'inkarr-disabled',
          kind: ServiceInstanceKind.inkarr,
          name: 'Inkarr Disabled',
          baseUrl: 'http://inkarr-disabled:8080',
          apiKey: 'i-key',
          enabled: false,
          mediaTypes: const <MediaType>[MediaType.manga],
        )
        ..instances.createInstance(
          id: 'phonarr-1',
          kind: ServiceInstanceKind.phonarr,
          name: 'Phonarr',
          baseUrl: 'http://phonarr:8082',
          apiKey: 'p-key',
          mediaTypes: const <MediaType>[MediaType.audio],
        )
        ..requests.createMediaRequest(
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
        final memberResp = await portal.send(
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
        expect(memberResp.statusCode, 403);

        final adminResp = await portal.send(
          'POST',
          '/api/v1/requests',
          apiKey: portal.adminAdultKey,
          body: <String, Object?>{
            'mediaType': 'movie',
            'providerId': 'tmdb',
            'externalId': '999',
            'title': 'Bad Target',
            'isAdult': false,
            'targetInstanceId': targetId,
          },
        );
        expect(adminResp.statusCode, expectedStatus);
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
        portal.database.users.getUserById(portal.memberSfw.id)!.quotaLimit,
        isNull,
      );

      portal.database.library.upsertLibraryItem(
        id: CanonicalMediaId(
          mediaType: MediaType.audio,
          providerId: testStore.key,
          externalId: 'RJ888888',
        ),
        title: 'Oversized Extra',
        isAdult: false,
        instanceId: 'phonarr-1',
      );
      final removedExtraResp = await portal.send(
        'GET',
        '/api/v1/library/audio/${testStore.key}/RJ888888/extras/file?id=big.bin',
        apiKey: portal.adminAdultKey,
      );
      expect(removedExtraResp.statusCode, 404);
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
        ..instances.createInstance(
          id: 'radarr-1',
          kind: ServiceInstanceKind.radarr,
          name: 'Radarr 1',
          baseUrl: 'http://radarr-1:7878',
          apiKey: 'r-key',
          mediaTypes: const <MediaType>[MediaType.movie],
          isAdult: false,
        )
        ..instances.createInstance(
          id: 'inkarr-sfw',
          kind: ServiceInstanceKind.inkarr,
          name: 'Inkarr SFW',
          baseUrl: 'http://inkarr-sfw:8080',
          apiKey: 'i-sfw',
          mediaTypes: const <MediaType>[MediaType.manga],
          isAdult: false,
        );

      final createdReq = await portal.app.requestService.createRequest(
        requester: portal.adminSfw,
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
      final storedReq = portal.database.requests.getMediaRequestById(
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

      final requestAdultId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: testStore.key,
        externalId: 'RJ777002',
      );
      portal.database.requests.createMediaRequest(
        mediaId: requestAdultId,
        title: 'Adult Req Only',
        isAdult: true,
        status: RequestStatus.pending,
      );

      final badTypeReq = portal.database.requests.createMediaRequest(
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

      final flippedReq = portal.database.requests.createMediaRequest(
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
      portal.database.library.upsertLibraryItem(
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
        portal.database.library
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
        portal.database.requests.getMediaRequestById(flippedReq.id)!.isAdult,
        isTrue,
      );

      final optionTargetReq = portal.database.requests.createMediaRequest(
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
        portal.database.requests
            .getMediaRequestById(optionTargetReq.id)!
            .status,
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
      var inkarrSearchCalls = 0;
      final portal = _buildPortal(
        configDir: tempDir,
        tmdbApiKey: 'tmdb-key',
        internalHttpClient: MockClient((request) async {
          if (request.url.host == 'inkarr-sfw' &&
              request.url.path == '/api/v1/catalog/search') {
            inkarrSearchCalls += 1;
            return http.Response('unexpected', 500);
          }
          return http.Response('not found', 404);
        }),
        metadataHttpClient: MockClient((request) async {
          if (request.url.host == 'api.themoviedb.org') {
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
          }
          if (request.url.host == 'graphql.anilist.co') {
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
          }
          return http.Response('not found', 404);
        }),
      );
      portal.database.instances.createInstance(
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
      portal.database.auth.createSession(
        tokenHash: tokenHash,
        userId: portal.memberSfw.id,
        expiresAt: portal.now.add(const Duration(days: 1)),
        now: portal.now,
      );
      expect(
        portal.database.auth.getSession(tokenHash, now: portal.now),
        isNotNull,
      );
      expect(
        (await portal.send(
          'PATCH',
          '/api/v1/users/${portal.memberSfw.id}',
          apiKey: portal.adminAdultKey,
          body: const <String, Object?>{'enabled': false},
        )).statusCode,
        200,
      );
      expect(
        portal.database.auth.getSession(tokenHash, now: portal.now),
        isNull,
      );

      final scoped = await portal.app.discoverService.browseCatalog(
        mediaTypeFilter: 'manga',
        providerId: 'example',
        query: 'hit',
        serverAllowAdult: false,
        userAllowAdult: false,
      );
      expect(scoped['items'], isEmpty);
      expect(inkarrSearchCalls, 0);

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
    test('ratchets library sync from adult request and removes extras/actions routes', () async {
      final portal = _buildPortal(
        configDir: tempDir,
        internalHttpClient: MockClient((request) async {
          if (request.url.host == 'komga-general' &&
              request.url.path == '/api/v1/series') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'content': <Map<String, Object?>>[
                  <String, Object?>{
                    'id': 'KS-810001',
                    'name': 'Synced Ratcheted Manga',
                    'metadata': <String, Object?>{
                      'tags': <String>[],
                      'links': <Object?>[],
                    },
                  },
                ],
              }),
              200,
            );
          }
          return http.Response('not found', 404);
        }),
      );
      portal.database.instances.createInstance(
        id: 'komga-general',
        kind: ServiceInstanceKind.komga,
        name: 'General Komga',
        baseUrl: 'http://komga-general:25600',
        apiKey: 'k-key',
        isAdult: false,
        mediaTypes: const <MediaType>[MediaType.manga],
      );

      final mediaId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'komga',
        externalId: 'KS-810001',
      );
      portal.database.requests.createMediaRequest(
        mediaId: mediaId,
        title: 'Adult Request for General Instance',
        isAdult: true,
        requestedByUserId: portal.memberAdult.id,
        status: RequestStatus.submitted,
      );
      final syncResp = await portal.send(
        'POST',
        '/api/v1/library/sync',
        apiKey: portal.adminAdultKey,
        body: const <String, Object?>{},
      );
      expect(syncResp.statusCode, 200);
      expect(portal.database.library.getLibraryItem(mediaId)!.isAdult, isTrue);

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
          '/api/v1/library/manga/komga/KS-810001/extras',
          apiKey: portal.memberSfwKey,
        )).statusCode,
        404,
      );
      expect(
        (await portal.send(
          'POST',
          '/api/v1/library/manga/komga/KS-810001/actions/hydrate',
          apiKey: portal.memberSfwKey,
          body: const <String, Object?>{},
        )).statusCode,
        404,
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
        ..instances.createInstance(
          id: 'inkarr-general',
          kind: ServiceInstanceKind.inkarr,
          name: 'General Inkarr',
          baseUrl: 'http://inkarr-general:8080',
          apiKey: 'i-key',
          webhookSecret: 'hook-general',
          isAdult: false,
          mediaTypes: const <MediaType>[MediaType.manga],
        )
        ..instances.createInstance(
          id: 'phonarr-general',
          kind: ServiceInstanceKind.phonarr,
          name: 'General Phonarr',
          baseUrl: 'http://phonarr-general:8080',
          apiKey: 'p-key',
          isAdult: false,
          mediaTypes: const <MediaType>[MediaType.audio],
        )
        ..instances.createInstance(
          id: 'adult-disabled-audio',
          kind: ServiceInstanceKind.phonarr,
          name: 'Disabled Adult Phonarr',
          baseUrl: 'http://adult-disabled-audio:8080',
          apiKey: 'a-key',
          isAdult: true,
          enabled: false,
          mediaTypes: const <MediaType>[MediaType.audio],
        );

      final completedAdultTargetReq = portal.database.requests
          .createMediaRequest(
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
        portal.database.requests
            .getMediaRequestById(completedAdultTargetReq.id)!
            .isAdult,
        isTrue,
      );

      final locallyAdultMedia = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: testStore.key,
        externalId: 'RJ820002',
      );
      final locallyAdultPending = portal.database.requests.createMediaRequest(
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
      final locallyAdultListPending = portal.database.requests
          .createMediaRequest(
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
        portal.database.requests
            .getMediaRequestById(locallyAdultPending.id)!
            .status,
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
        portal.database.requests
            .getMediaRequestById(locallyAdultPending.id)!
            .status,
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
      portal.database.library.upsertLibraryItem(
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
        404,
      );
      expect(
        (await portal.send(
          'GET',
          '/api/v1/discover/manga/tmdb/1/releases',
          apiKey: portal.memberAdultKey,
        )).statusCode,
        404,
      );
      expect(
        (await portal.send(
          'GET',
          '/api/v1/catalog/manga/tmdb/1',
          apiKey: portal.memberAdultKey,
        )).statusCode,
        404,
      );

      final hookMediaId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: testStore.key,
        externalId: 'RJ830001',
      );
      final webhookTargetReq = portal.database.requests.createMediaRequest(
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
        portal.database.requests
            .getMediaRequestById(webhookTargetReq.id)!
            .isAdult,
        isTrue,
      );
      expect(
        portal.database.library.getLibraryItem(hookMediaId)!.isAdult,
        isTrue,
      );
      expect(notifiedUrls, const <String>['https://hooks.example.com/adult']);
    });

    test('rejected approve with adult targetInstanceId override does not ratchet SFW request or media', () async {
      final portal = _buildPortal(configDir: tempDir);
      portal.database.instances.createInstance(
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
      final pendingSfw = portal.database.requests.createMediaRequest(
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
      final reloadedPending = portal.database.requests.getMediaRequestById(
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
      final terminalSfw = portal.database.requests.createMediaRequest(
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
        portal.database.requests.getMediaRequestById(terminalSfw.id)!.isAdult,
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
        portal.database.library.upsertLibraryItem(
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
      portal.database.library.upsertLibraryItem(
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
        portal.database.library.upsertLibraryItem(
          id: id,
          title: 'Item ${id.externalId}',
          isAdult: false,
          updatedAt: baseTime.add(Duration(minutes: offsetMinutes)),
        );
      }

      // Direct DB insert leaves library_items.is_adult = 0; NOT EXISTS must hide it immediately.
      portal.database.requests.createMediaRequest(
        mediaId: sfwWithDirectAdultRequest,
        title: 'Direct Adult Request',
        isAdult: true,
        status: RequestStatus.pending,
      );
      expect(
        portal.database.library
            .getLibraryItem(sfwWithDirectAdultRequest)!
            .isAdult,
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
        portal.database.library
            .getLibraryItem(sfwWithServiceAdultRequest)!
            .isAdult,
        isTrue,
      );

      // CoverStore.registerCover eagerly ratchets existing library_items rows.
      portal.app.coverStore.registerCover(
        mediaId: sfwWithAdultCoverAfter,
        isAdult: true,
        remoteUrl: 'https://$testCoverHost/adult-after.jpg',
      );
      expect(
        portal.database.library.getLibraryItem(sfwWithAdultCoverAfter)!.isAdult,
        isTrue,
      );

      // Adult cover registered before direct library upsert must still not leak in total/hasMore.
      portal.app.coverStore.registerCover(
        mediaId: sfwWithAdultCoverBefore,
        isAdult: true,
        remoteUrl: 'https://$testCoverHost/adult-before.jpg',
      );
      portal.database.library.upsertLibraryItem(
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
        portal.database.library.upsertLibraryItem(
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

    test(
      'getItemDetail marks requested season beyond 200 newer active requests',
      () async {
        final portal = _buildPortal(
          configDir: tempDir,
          tmdbApiKey: 'tmdb-key',
          metadataHttpClient: MockClient((request) async {
            if (request.url.host == 'api.themoviedb.org' &&
                request.url.path == '/3/tv/777') {
              return http.Response(
                jsonEncode(<String, Object?>{
                  'id': 777,
                  'name': 'Long Tail Show',
                  'adult': false,
                  'seasons': <Map<String, Object?>>[
                    <String, Object?>{
                      'season_number': 1,
                      'name': 'Season 1',
                      'episode_count': 12,
                    },
                  ],
                }),
                200,
              );
            }
            return http.Response('not found', 404);
          }),
        );

        // Older active request for TV show 777 Season 1
        portal.database.requests.createMediaRequest(
          mediaId: CanonicalMediaId(
            mediaType: MediaType.tv,
            providerId: 'tmdb',
            externalId: '777',
          ),
          title: 'Long Tail Show',
          isAdult: false,
          status: RequestStatus.submitted,
          options: const <String, Object?>{
            'seasons': <int>[1],
          },
          now: portal.now.subtract(const Duration(days: 30)),
        );
        // 205 newer active requests for unrelated titles
        for (var index = 0; index < 205; index += 1) {
          portal.database.requests.createMediaRequest(
            mediaId: CanonicalMediaId(
              mediaType: MediaType.movie,
              providerId: 'tmdb',
              externalId: '${9000 + index}',
            ),
            title: 'Noise $index',
            isAdult: false,
            status: RequestStatus.submitted,
            now: portal.now,
          );
        }

        final detail = await portal.app.discoverService.getItemDetail(
          mediaId: CanonicalMediaId(
            mediaType: MediaType.tv,
            providerId: 'tmdb',
            externalId: '777',
          ),
          serverAllowAdult: false,
          userAllowAdult: false,
        );
        final seasons = (detail['seasons'] as List)
            .cast<Map<String, Object?>>();
        expect(seasons.single['availabilityStatus'], 'requested');
      },
    );

    test('PortalSerializers.mediaItem emits language when non-empty', () {
      final withLang = PortalSerializers.mediaItem(
        CatalogItem(
          id: CanonicalMediaId(
            mediaType: MediaType.movie,
            providerId: 'tmdb',
            externalId: '42',
          ),
          title: 'JP Film',
          language: 'ja',
          contentRating: ContentRating.safe,
          isAdult: false,
        ),
      );
      expect(withLang['language'], 'ja');

      final withoutLang = PortalSerializers.mediaItem(
        CatalogItem(
          id: CanonicalMediaId(
            mediaType: MediaType.movie,
            providerId: 'tmdb',
            externalId: '43',
          ),
          title: 'No Lang',
          language: '',
          contentRating: ContentRating.safe,
          isAdult: false,
        ),
      );
      expect(withoutLang.containsKey('language'), isFalse);
    });

    test('getItemDetail marks failed requests re-requestable, records lastError on errors, maps FormatException to 502, and gates concurrency', () async {
      final detailStarted = Completer<void>();
      final releaseDetail = Completer<void>();
      var inFlight = 0;
      var maxInFlight = 0;
      var mode = 'ok';
      final database = UniseerrDatabase.inMemory();
      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          tmdbApiKey: 'tmdb-key',
          anilistEnabled: false,
        ),
        database: database,
        metadataHttpClient: MockClient((request) async {
          inFlight += 1;
          if (inFlight > maxInFlight) {
            maxInFlight = inFlight;
          }
          try {
            if (mode == 'gate') {
              if (!detailStarted.isCompleted) {
                detailStarted.complete();
              }
              await releaseDetail.future;
            }
            if (mode == 'boom') {
              return http.Response('upstream boom', 503);
            }
            return http.Response(
              jsonEncode(<String, Object?>{
                'id': 500,
                'title': 'Retryable Movie',
                'adult': false,
                'poster_path': '/ok.jpg',
              }),
              200,
            );
          } finally {
            inFlight -= 1;
          }
        }),
      );
      addTearDown(app.close);

      final movieId = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '500',
      );
      database.requests.createMediaRequest(
        mediaId: movieId,
        title: 'Retryable Movie',
        isAdult: false,
        status: RequestStatus.failed,
      );
      final detail = await app.discoverService.getItemDetail(
        mediaId: movieId,
        serverAllowAdult: false,
        userAllowAdult: false,
      );
      expect(detail['availabilityStatus'], 'none');

      // Malformed detail payload from an extension -> UpstreamError (502) and records lastError.
      const badDetailScript = '''
function* manifest() {
  return {
    id: 'bad_detail',
    name: 'Bad Detail',
    version: '1.0.0',
    apps: ['uniseerr'],
    hosts: ['api.bad.example.com'],
    covers: ['cdn.bad.example.com'],
    media: ['movie'],
    contentRating: 'safe',
    languages: ['en'],
    rails: [],
    settings: []
  };
}
function* detail(input) {
  return { items: [{ externalId: input.id, mediaType: 'movie', title: '' }] };
}
''';
      final extDir = Directory(
        '${tempDir.path}${Platform.pathSeparator}extensions',
      )..createSync(recursive: true);
      File('${extDir.path}${Platform.pathSeparator}bad_detail.js')
          .writeAsStringSync(badDetailScript);
      final badDetailSha = sha256Hex(badDetailScript);
      database.metadataExtensions.upsertInstalled(
        id: 'bad_detail',
        name: 'Bad Detail',
        version: '1.0.0',
        description: 'Returns malformed detail.',
        manifest: const <String, Object?>{
          'id': 'bad_detail',
          'name': 'Bad Detail',
          'version': '1.0.0',
          'apps': <String>['uniseerr'],
          'hosts': <String>['api.bad.example.com'],
          'covers': <String>['cdn.bad.example.com'],
          'media': <String>['movie'],
          'contentRating': 'safe',
          'languages': <String>['en'],
          'rails': <Map<String, Object?>>[],
          'settings': <Map<String, Object?>>[],
        },
        scriptPath: 'bad_detail.js',
        expectedSha256: badDetailSha,
        approvedSha256: badDetailSha,
        isBuiltin: false,
        enabled: true,
        showInDiscover: false,
        contentRating: 'safe',
        languages: const <String>['en'],
        media: const <String>['movie'],
        hosts: const <String>['api.bad.example.com'],
        covers: const <String>['cdn.bad.example.com'],
      );
      await expectLater(
        () => app.discoverService.getItemDetail(
          mediaId: CanonicalMediaId(
            mediaType: MediaType.movie,
            providerId: 'bad_detail',
            externalId: '501',
          ),
          serverAllowAdult: false,
          userAllowAdult: false,
        ),
        throwsA(isA<UpstreamError>()),
      );
      expect(
        database.metadataExtensions.getInstalledById('bad_detail')?.lastError,
        isNotNull,
      );

      // Non-timeout HTTP error records lastError.
      mode = 'boom';
      await expectLater(
        () => app.discoverService.getItemDetail(
          mediaId: CanonicalMediaId(
            mediaType: MediaType.movie,
            providerId: 'tmdb',
            externalId: '502',
          ),
          serverAllowAdult: false,
          userAllowAdult: false,
        ),
        throwsA(isA<DomainError>()),
      );
      expect(
        database.metadataExtensions.getInstalledById('tmdb')?.lastError,
        isNotNull,
      );

      // Concurrency gate bounds combined detail + provider browse calls.
      mode = 'gate';
      final gatedApp = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          tmdbApiKey: 'tmdb-key',
          anilistEnabled: false,
        ),
        database: database,
        metadataHttpClient: MockClient((request) async {
          inFlight += 1;
          if (inFlight > maxInFlight) {
            maxInFlight = inFlight;
          }
          try {
            if (!detailStarted.isCompleted) {
              detailStarted.complete();
            }
            await releaseDetail.future;
            return http.Response(
              jsonEncode(<String, Object?>{
                'id': 500,
                'title': 'Gated',
                'adult': false,
                'results': const <Object?>[],
              }),
              200,
            );
          } finally {
            inFlight -= 1;
          }
        }),
      );
      addTearDown(gatedApp.close);
      // Create a custom DiscoverService with extensionConcurrency: 1.
      final limitedDiscover = DiscoverService(
        database: database,
        coverStore: gatedApp.coverStore,
        metadataExtensionService: gatedApp.metadataExtensionService,
        extensionConcurrency: 1,
      );
      inFlight = 0;
      maxInFlight = 0;
      final f1 = limitedDiscover.getItemDetail(
        mediaId: movieId,
        serverAllowAdult: false,
        userAllowAdult: false,
      );
      final f2 = limitedDiscover.browseCatalog(
        providerId: 'tmdb',
        mediaTypeFilter: 'movie',
        serverAllowAdult: false,
        userAllowAdult: false,
      );
      await detailStarted.future;
      releaseDetail.complete();
      await Future.wait(<Future<Object?>>[f1, f2]);
      expect(maxInFlight, 1);
    });

    test('repeated GET /api/v1/discover cache hits skip CoverStore index rewrites and chunk batched lookups', () async {
      var renameCalls = 0;
      final database = UniseerrDatabase.inMemory()
        ..settings.set('allowAdultContent', 'true');
      addTearDown(database.close);
      final admin = database.users.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
        allowAdult: true,
        now: DateTime.utc(2026, 4, 1),
      );
      final coverStore = CoverStore(
        configDir: tempDir.path,
        database: database,
        indexSaveDebounce: Duration.zero,
        beforeRenameIndexFile: (_) {
          renameCalls += 1;
        },
      );
      addTearDown(coverStore.close);

      final items = List<Map<String, Object?>>.generate(
        20,
        (index) => <String, Object?>{
          'id': 1000 + index,
          'title': 'Movie $index',
          'poster_path': '/poster-$index.jpg',
          'release_date': '2026-01-01',
          'vote_average': 7.5,
          'adult': false,
        },
      );
      final mockMetadata = MockClient((request) async {
        return http.Response(
          jsonEncode(<String, Object?>{'results': items, 'total_pages': 1}),
          200,
        );
      });
      final config = UniseerrConfig(
        configDir: tempDir.path,
        allowAdultContent: true,
        tmdbApiKey: 'tmdb-test-key',
        anilistEnabled: false,
      );
      final extensionService = MetadataExtensionService(
        database: database,
        config: config,
        metadataHttpClient: mockMetadata,
        clock: () => DateTime.utc(2026, 4, 1),
      );
      addTearDown(extensionService.close);
      final authService = AuthService(
        database: database,
        config: config,
        clock: () => DateTime.utc(2026, 4, 1),
      );
      final apiKey =
          authService.createPersonalApiKey(user: admin, name: 'k')['key']!
              as String;
      final discoverService = DiscoverService(
        database: database,
        coverStore: coverStore,
        metadataExtensionService: extensionService,
      );
      final registry = RouteRegistry(authService: authService);
      registerDiscoverRoutes(
        registry,
        discoverService: discoverService,
        coverStore: coverStore,
      );
      final handler = const shelf.Pipeline()
          .addMiddleware(domainErrorMiddleware())
          .addHandler(registry.router.call);

      final cold = await handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost/api/v1/discover?mediaType=movie'),
          headers: <String, String>{'x-api-key': apiKey},
        ),
      );
      expect(cold.statusCode, 200);
      await pumpEventQueue();
      final pendingAfterCold = coverStore.pendingIndexSave;
      if (pendingAfterCold != null) {
        await pendingAfterCold;
      }
      final renamesAfterCold = renameCalls;
      expect(renamesAfterCold, greaterThan(0));

      final warm1 = await handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost/api/v1/discover?mediaType=movie'),
          headers: <String, String>{'x-api-key': apiKey},
        ),
      );
      final warm2 = await handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost/api/v1/discover?mediaType=movie'),
          headers: <String, String>{'x-api-key': apiKey},
        ),
      );
      expect(warm1.statusCode, 200);
      expect(warm2.statusCode, 200);
      await pumpEventQueue();
      final pendingAfterWarm = coverStore.pendingIndexSave;
      if (pendingAfterWarm != null) {
        await pendingAfterWarm;
      }
      expect(
        renameCalls,
        renamesAfterCold,
        reason:
            'Warm Discover cache hits must not rewrite CoverStore index.json',
      );

      // Verify >200 canonical media IDs chunk cleanly through SQLite repositories.
      final manyIds = List<CanonicalMediaId>.generate(
        250,
        (index) => CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '${5000 + index}',
        ),
      );
      database.library.upsertLibraryItem(
        id: manyIds.last,
        title: 'Last Chunk Movie',
        isAdult: true,
      );
      final libraryBatch = database.library.getLibraryItemsByIds(manyIds);
      expect(libraryBatch[manyIds.last]?.isAdult, isTrue);
    });
  });
}
