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

Future<void> main() async {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync(
      'uniseerr_library_discover_test_',
    );
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('Webhook ratchet, library sync RBAC/dedup, disabled/terminal webhooks, 400 parsing, covers, target validation, quota reset, and extras limit', () async {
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
    final database = UniseerrDatabase.inMemory()
      ..setSetting('allowAdultContent', 'true');
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, allowAdultContent: true),
      database: database,
      internalHttpClient: mockInternal,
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
          providerId: testStore.key,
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
        providerId: testStore.key,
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

  test('Options stripping, cover media ratchet, approval re-validation, instance adult ratchet, adult filtering, release ratchet, user disable session revocation, and browse provider forwarding', () async {
    final syncedHosts = <String>[];
    final revokedHosts = <String>[];
    final notifiedUrls = <String>[];

    final mockInternal = MockClient((request) async {
      final host = request.url.host;
      final path = request.url.path;
      if ((host == 'inkarr-sfw' || host == 'inkarr-adult') &&
          path.endsWith('/providers/${testStore.key}/session')) {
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
      providerId: testStore.key,
      externalId: 'RJ777001',
    );
    app.coverStore.registerCover(
      mediaId: coverAdultId,
      isAdult: true,
      remoteUrl: 'https://$testCoverHost/adult-cover.jpg',
    );
    expect(app.coverStore.isMediaAdult(coverAdultId), isTrue);
    await expectLater(
      () => app.requestService.createRequest(
        requester: memberSfw,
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

    // L1: searchReleases denies SFW users for media known adult via coverStore or request.
    await expectLater(
      () => app.discoverService.searchReleases(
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
        providerId: testStore.key,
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

  test('Library sync/read ratchet, request lifecycle ratchet and notification isolation, release search validation, and webhook local ratchet', () async {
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
      if (host == 'inkarr-general' && path == '/api/v1/releases/search') {
        return http.Response(jsonEncode(<Object?>[]), 200);
      }
      if (host == 'phonarr-general' && path == '/api/v1/releases/search') {
        return http.Response(jsonEncode(<Object?>[]), 200);
      }
      return http.Response('not found', 404);
    });
    final database = UniseerrDatabase.inMemory()
      ..setSetting('allowAdultContent', 'true')
      ..setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw')
      ..setSetting('adultWebhookUrl', 'https://hooks.example.com/adult');
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, allowAdultContent: true),
      database: database,
      internalHttpClient: mockInternal,
      notificationHttpClient: mockNotifications,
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
      providerId: testStore.key,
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
          'http://localhost:8080/api/v1/library/manga/${testStore.key}/RJ810001/extras',
        ),
        headers: <String, String>{'x-api-key': memberSfwKey},
      ),
    );
    expect(sfwExtrasResp.statusCode, 403);

    final sfwActionResp = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8080/api/v1/library/manga/${testStore.key}/RJ810001/actions/hydrate',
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
        providerId: testStore.key,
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
      providerId: testStore.key,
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
      remoteUrl: 'https://$testCoverHost/rj820002.jpg',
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
      providerId: testStore.key,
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
      remoteUrl: 'https://$testCoverHost/rj820003.jpg',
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
      providerId: testStore.key,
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
          'http://localhost:8080/api/v1/releases/search?query=foo&providerId=${testStore.key}&externalId=RJ777001',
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
      providerId: testStore.key,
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
      remoteUrl: 'https://$testCoverHost/rj830001.jpg',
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
  });
}
