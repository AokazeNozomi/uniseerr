import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr/uniseerr.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

final Uint8List _validPng = Uint8List.fromList(const <int>[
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

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('uniseerr_regressions_');
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('UniseerrTransports isolates cover, notification, OIDC, internal, and 50 MB extras clients', () {
    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        authMode: AuthMode.oidc,
        oidcIssuerUrl: 'https://issuer.example.com',
        oidcClientId: 'uniseerr-client',
      ),
      database: UniseerrDatabase.inMemory(),
    );
    addTearDown(app.close);

    final cover = app.transports.coverPublicClient as PublicHttpClient;
    expect(cover.httpsOnly, isTrue);
    expect(cover.maxRedirects, 0);
    expect(cover.exactHostOnly, isTrue);
    expect(cover.maxResponseBytes, CoverStore.defaultMaxImageBytes);

    final notify = app.transports.notificationPublicClient as PublicHttpClient;
    expect(notify.httpsOnly, isFalse);

    final oidc = app.transports.oidcPublicClient as PublicHttpClient;
    expect(oidc.httpsOnly, isTrue);

    final internal = app.transports.internalClient as NoRedirectHttpClient;
    expect(internal.maxResponseBytes, 10 * 1024 * 1024);

    final extras = app.transports.extrasInternalClient as NoRedirectHttpClient;
    expect(
      extras.maxResponseBytes,
      LibrarySyncService.defaultMaxExtraFileBytes,
    );
    expect(extras.maxResponseBytes, 50 * 1024 * 1024);
    expect(identical(internal, extras), isFalse);
    expect(identical(cover, notify), isFalse);
    expect(identical(cover, oidc), isFalse);

    final customCoverStore = CoverStore(
      configDir: tempDir.path,
      database: UniseerrDatabase.inMemory(),
      integrationService: app.integrationService,
      maxImageBytes: 2 * 1024 * 1024,
    );
    addTearDown(customCoverStore.close);
    expect(customCoverStore.maxImageBytes, 2 * 1024 * 1024);
  });

  test('CoverStore.fetchByToken recovers from PathNotFoundException during concurrent eviction', () async {
    final database = UniseerrDatabase.inMemory();
    final integration = IntegrationService(database: database);
    var fetchCount = 0;
    var evictedMidRead = false;
    final store = CoverStore(
      configDir: tempDir.path,
      database: database,
      integrationService: integration,
      publicHttpClient: MockClient((request) async {
        fetchCount += 1;
        return http.Response.bytes(_validPng, 200);
      }),
      beforeReadCachedFile: (file) {
        if (!evictedMidRead) {
          evictedMidRead = true;
          file.deleteSync();
        }
      },
    );
    addTearDown(store.close);
    addTearDown(database.close);

    final token = sha256Hex(
      'movie:tmdb:101|https://image.tmdb.org/t/p/w500/evict.png',
    );
    store.registerCover(
      mediaId: const CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '101',
      ),
      isAdult: false,
      remoteUrl: 'https://image.tmdb.org/t/p/w500/evict.png',
    );

    // Seed the cache file so exists() returns true; beforeReadCachedFile then
    // deletes it immediately before readAsBytes(), deterministically raising
    // PathNotFoundException and exercising the re-fetch fallback.
    final cacheDir = Directory(path.join(tempDir.path, 'image_cache'))
      ..createSync(recursive: true);
    final cacheFile = File(path.join(cacheDir.path, '$token.bin'));
    cacheFile.writeAsBytesSync(_validPng);

    final served = await store.fetchByToken(
      token: token,
      serverAllowAdult: false,
      userAllowAdult: false,
    );
    expect(evictedMidRead, isTrue);
    expect(fetchCount, 1);
    expect(served.contentType, 'image/png');
    expect(served.bytes, _validPng);
  });

  test('DiscoverService respects mismatched providerId/mediaType, normalizes cache keys, and gates enabledDomains', () async {
    var tmdbCalls = 0;
    var inkarrCalls = 0;
    final database = UniseerrDatabase.inMemory();
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, anilistEnabled: false),
      database: database,
      tmdbClient: TmdbClient(
        apiKey: 'tmdb-key',
        httpClient: MockClient((request) async {
          tmdbCalls += 1;
          return http.Response(
            jsonEncode(<String, Object?>{
              'results': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 1,
                  'title': 'Sample Movie',
                  'adult': false,
                },
              ],
            }),
            200,
          );
        }),
      ),
      internalHttpClient: MockClient((request) async {
        inkarrCalls += 1;
        return http.Response('unexpected', 500);
      }),
    );
    addTearDown(app.close);

    database.createInstance(
      id: 'ink-1',
      kind: ServiceInstanceKind.inkarr,
      name: 'Inkarr',
      baseUrl: 'http://inkarr:8080',
      apiKey: 'key',
      mediaTypes: const <MediaType>[MediaType.manga],
    );

    final nonexistent = await app.discoverService.browseCatalog(
      providerId: 'nonexistent',
      mediaTypeFilter: 'movie',
      serverAllowAdult: false,
      userAllowAdult: false,
    );
    expect(nonexistent['items'], isEmpty);
    expect(tmdbCalls, 0);

    final tmdbAnime = await app.discoverService.browseCatalog(
      providerId: 'tmdb',
      mediaTypeFilter: 'anime',
      serverAllowAdult: false,
      userAllowAdult: false,
    );
    expect(tmdbAnime['items'], isEmpty);
    expect(tmdbCalls, 0);

    await app.discoverService.browseCatalog(
      providerId: ' TMDB ',
      mediaTypeFilter: ' MOVIE ',
      serverAllowAdult: false,
      userAllowAdult: false,
    );
    await app.discoverService.browseCatalog(
      providerId: 'tmdb',
      mediaTypeFilter: 'movie',
      serverAllowAdult: false,
      userAllowAdult: false,
    );
    expect(tmdbCalls, 1);

    await expectLater(
      () => app.discoverService.getItemDetail(
        mediaId: const CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'unknown',
          externalId: '999',
        ),
        serverAllowAdult: false,
        userAllowAdult: false,
      ),
      throwsA(isA<NotFoundError>()),
    );
    expect(inkarrCalls, 0);

    database.setSetting('enabledDomains', 'manga');
    await expectLater(
      () => app.discoverService.getItemDetail(
        mediaId: const CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '1',
        ),
        serverAllowAdult: false,
        userAllowAdult: false,
      ),
      throwsA(
        isA<ForbiddenError>().having((e) => e.code, 'code', 'domain_disabled'),
      ),
    );
  });

  test(
    'LibrarySyncService skips malformed items without aborting instance sync',
    () async {
      final warnings = <String>[];
      final database = UniseerrDatabase.inMemory()
        ..createInstance(
          id: 'radarr-1',
          kind: ServiceInstanceKind.radarr,
          name: 'Radarr',
          baseUrl: 'http://radarr:7878',
          apiKey: 'r-key',
          mediaTypes: const <MediaType>[MediaType.movie],
        );
      final integration = IntegrationService(
        database: database,
        httpClient: MockClient((request) async {
          return http.Response(
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{
                'id': 1,
                'title': '   ',
                'tmdbId': 100,
                'monitored': true,
                'hasFile': true,
              },
              <String, Object?>{
                'id': 2,
                'title': 'Valid Movie',
                'tmdbId': 200,
                'monitored': true,
                'hasFile': true,
              },
            ]),
            200,
          );
        }),
      );
      final coverStore = CoverStore(
        configDir: tempDir.path,
        database: database,
        integrationService: integration,
      );
      final logger = Logger('test.library_sync')
        ..onRecord.listen((record) => warnings.add(record.message));
      final syncService = LibrarySyncService(
        database: database,
        integrationService: integration,
        coverStore: coverStore,
        httpClient: integration.httpClient,
        logger: logger,
      );
      addTearDown(coverStore.close);
      addTearDown(database.close);

      final summary = await syncService.syncAll();
      expect(summary['synced'], 1);
      expect(
        database.getLibraryItem(
          const CanonicalMediaId(
            mediaType: MediaType.movie,
            providerId: 'tmdb',
            externalId: '200',
          ),
        ),
        isNotNull,
      );
      expect(warnings, hasLength(1));
    },
  );

  test('RequestService sends request_failed on dispatch failure and does not ratchet on 409/400 for adult admin', () async {
    final notifiedEvents = <String>[];
    final database = UniseerrDatabase.inMemory()
      ..setSetting('allowAdultContent', 'true')
      ..setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw')
      ..createInstance(
        id: 'radarr-1',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr',
        baseUrl: 'http://radarr:7878',
        apiKey: 'r-key',
        mediaTypes: const <MediaType>[MediaType.movie],
      )
      ..createInstance(
        id: 'adult-audio',
        kind: ServiceInstanceKind.phonarr,
        name: 'Adult Audio',
        baseUrl: 'http://phonarr:8080',
        apiKey: 'p-key',
        mediaTypes: const <MediaType>[MediaType.audio],
        isAdult: true,
      );

    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, allowAdultContent: true),
      database: database,
      internalHttpClient: MockClient((request) async {
        return http.Response('boom', 500);
      }),
      notificationHttpClient: MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, Object?>;
        notifiedEvents.add('${body['event']}');
        return http.Response('ok', 200);
      }),
    );
    addTearDown(app.close);

    final adminAdult = database.createInitialAdmin(
      username: 'admin-adult',
      displayName: 'Adult Admin',
      allowAdult: true,
    );

    final failed = await app.requestService.createRequest(
      requester: adminAdult,
      serverAllowAdult: true,
      payload: const <String, Object?>{
        'mediaType': 'movie',
        'providerId': 'tmdb',
        'externalId': '999',
        'title': 'Broken Dispatch',
        'isAdult': false,
      },
    );
    expect(failed['status'], 'failed');
    expect(notifiedEvents, const <String>['request_failed']);

    final pendingMovie = database.createMediaRequest(
      mediaId: const CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '888',
      ),
      title: 'Pending Movie',
      isAdult: false,
      requestedByUserId: adminAdult.id,
      status: RequestStatus.pending,
    );
    await expectLater(
      () => app.requestService.approveRequest(
        admin: adminAdult,
        serverAllowAdult: true,
        requestId: pendingMovie.id,
        targetInstanceId: 'adult-audio',
      ),
      throwsA(isA<ValidationError>()),
    );
    expect(database.getMediaRequestById(pendingMovie.id)!.isAdult, isFalse);

    final doneMovie = database.createMediaRequest(
      mediaId: const CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '889',
      ),
      title: 'Already Done',
      isAdult: false,
      requestedByUserId: adminAdult.id,
      status: RequestStatus.available,
      options: const <String, Object?>{'targetInstanceId': 'adult-audio'},
    );
    await expectLater(
      () => app.requestService.approveRequest(
        admin: adminAdult,
        serverAllowAdult: true,
        requestId: doneMovie.id,
      ),
      throwsA(isA<ConflictError>()),
    );
    expect(database.getMediaRequestById(doneMovie.id)!.isAdult, isFalse);
  });

  test(
    'Admin and watch-rule routes reject wrong-typed JSON fields with 400',
    () async {
      final database = UniseerrDatabase.inMemory();
      final app = UniseerrApp.create(
        config: UniseerrConfig(configDir: tempDir.path),
        database: database,
      );
      addTearDown(app.close);

      final admin = database.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
      );
      final key =
          app.authService.createPersonalApiKey(user: admin, name: 'adm')['key']
              as String;
      final headers = <String, String>{
        'x-api-key': key,
        'content-type': 'application/json',
      };

      for (final payload in const <Map<String, Object?>>[
        <String, Object?>{'allowAdultContent': 'true'},
        <String, Object?>{'defaultQuota': 'abc'},
        <String, Object?>{'enabledDomains': 'movie'},
        <String, Object?>{
          'enabledDomains': <Object?>[123],
        },
        <String, Object?>{'sfwWebhookUrl': 42},
      ]) {
        final response = await app.handler(
          shelf.Request(
            'PATCH',
            Uri.parse('http://localhost:8080/api/v1/settings'),
            headers: headers,
            body: jsonEncode(payload),
          ),
        );
        expect(response.statusCode, 400, reason: 'Payload $payload must 400');
      }

      for (final payload in const <Map<String, Object?>>[
        <String, Object?>{'displayName': ''},
        <String, Object?>{'allowAdult': 'true'},
        <String, Object?>{'quotaWindowDays': '7'},
        <String, Object?>{'autoApprove': 1},
      ]) {
        final response = await app.handler(
          shelf.Request(
            'PATCH',
            Uri.parse('http://localhost:8080/api/v1/users/${admin.id}'),
            headers: headers,
            body: jsonEncode(payload),
          ),
        );
        expect(response.statusCode, 400, reason: 'Payload $payload must 400');
      }

      final badWatchRule = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8080/api/v1/watch-rules'),
          headers: headers,
          body: jsonEncode(<String, Object?>{
            'name': 'Bad Pages',
            'mediaType': 'movie',
            'providerId': 'tmdb',
            'query': 'matrix',
            'maxPages': '5',
          }),
        ),
      );
      expect(badWatchRule.statusCode, 400);
    },
  );

  test('DiscoverService.getItemDetail returns domain_disabled before adult_policy_denied', () async {
    final database = UniseerrDatabase.inMemory();
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, anilistEnabled: false),
      database: database,
    );
    addTearDown(app.close);

    const adultMovie = CanonicalMediaId(
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      externalId: '505',
    );
    database.upsertLibraryItem(
      id: adultMovie,
      title: 'Hidden Adult Movie',
      isAdult: true,
    );
    database.setSetting('enabledDomains', 'manga');

    await expectLater(
      () => app.discoverService.getItemDetail(
        mediaId: adultMovie,
        serverAllowAdult: false,
        userAllowAdult: false,
      ),
      throwsA(
        isA<ForbiddenError>().having((e) => e.code, 'code', 'domain_disabled'),
      ),
    );
  });

  test('DiscoverService.getItemDetail re-checks fresh SQLite adult flag after upstream await', () async {
    final database = UniseerrDatabase.inMemory();
    const movieId = CanonicalMediaId(
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      externalId: '42',
    );
    database.upsertLibraryItem(
      id: movieId,
      title: 'Previously SFW Movie',
      isAdult: false,
    );

    var upstreamCalled = false;
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, anilistEnabled: false),
      database: database,
      tmdbClient: TmdbClient(
        apiKey: 'tmdb-key',
        httpClient: MockClient((request) async {
          upstreamCalled = true;
          // Simulate concurrent adult ratchet while upstream fetch is in flight.
          database.ratchetLibraryItemAdult(movieId);
          return http.Response(
            jsonEncode(<String, Object?>{
              'id': 42,
              'title': 'Previously SFW Movie',
              'adult': false,
            }),
            200,
          );
        }),
      ),
    );
    addTearDown(app.close);

    await expectLater(
      () => app.discoverService.getItemDetail(
        mediaId: movieId,
        serverAllowAdult: false,
        userAllowAdult: false,
      ),
      throwsA(
        isA<ForbiddenError>().having(
          (e) => e.code,
          'code',
          'adult_policy_denied',
        ),
      ),
    );
    expect(upstreamCalled, isTrue);
  });

  test('directHostContextMiddleware preserves explicit null from custom directHostResolver', () async {
    final database = UniseerrDatabase.inMemory();
    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        authMode: AuthMode.external,
        trustedProxies: TrustedProxyPolicy.parse('10.0.0.1'),
      ),
      database: database,
      directHostResolver: (_) => null,
    );
    addTearDown(app.close);

    final response = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8080/api/v1/auth/status'),
        headers: const <String, String>{'remote-user': 'spoofed-user'},
        context: <String, Object>{
          'shelf.io.connection_info': _FakeHttpConnectionInfo(
            InternetAddress('10.0.0.1'),
          ),
        },
      ),
    );
    expect(response.statusCode, 200);
    final payload = jsonDecode(await response.readAsString()) as Map;
    expect(payload['authenticated'], isFalse);

    final resolvedRequest = shelf.Request(
      'GET',
      Uri.parse('http://localhost:8080/api/v1/auth/status'),
      context: <String, Object>{
        directHostResolvedContextKey: true,
        'shelf.io.connection_info': _FakeHttpConnectionInfo(
          InternetAddress('10.0.0.1'),
        ),
      },
    );
    expect(authRequestContextFromShelf(resolvedRequest).remoteAddress, isNull);
  });

  test('AuthRequestContext merges mixed-case duplicate header keys', () {
    final database = UniseerrDatabase.inMemory();
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path),
      database: database,
    );
    addTearDown(app.close);

    final context = AuthRequestContext(
      uri: Uri.parse('http://localhost:8080/api/v1/requests'),
      headersAll: const <String, List<String>>{
        'X-Api-Key': <String>['first-key'],
        'x-api-key': <String>['second-key'],
      },
    );
    expect(context.headersAll['x-api-key'], const <String>[
      'first-key',
      'second-key',
    ]);
    expect(
      () => app.authService.requireAuth(context),
      throwsA(isA<UnauthorizedError>()),
    );
  });

  test('AUTH_MODE=external retries cleanly when concurrent login triggers ConflictError', () async {
    final database = UniseerrDatabase.inMemory();
    final config = UniseerrConfig(
      configDir: tempDir.path,
      authMode: AuthMode.external,
      trustedProxies: TrustedProxyPolicy.parse('10.0.0.1'),
    );
    UserRecord? winningFirstUser;
    UserRecord? winningSecondUser;
    var firstConflictTriggered = false;
    var secondConflictTriggered = false;

    final authService = AuthService(
      database: database,
      config: config,
      beforeCreateExternalUser: (username, attempt) {
        if (username == 'concurrent-first' && attempt == 0) {
          firstConflictTriggered = true;
          winningFirstUser = database.createInitialAdmin(
            username: username,
            displayName: 'Winning First',
          );
        } else if (username == 'concurrent-second' && attempt == 0) {
          secondConflictTriggered = true;
          winningSecondUser = database.createUser(
            username: username,
            displayName: 'Winning Second',
          );
        }
      },
    );
    addTearDown(database.close);

    final firstAuth = authService.requireAuth(
      AuthRequestContext(
        uri: Uri.parse('http://localhost:8080/api/v1/auth/status'),
        headersAll: const <String, List<String>>{
          'remote-user': <String>['concurrent-first'],
        },
        remoteAddress: '10.0.0.1',
      ),
    );
    expect(firstConflictTriggered, isTrue);
    expect(winningFirstUser, isNotNull);
    expect(firstAuth.user.id, winningFirstUser!.id);

    final secondAuth = authService.requireAuth(
      AuthRequestContext(
        uri: Uri.parse('http://localhost:8080/api/v1/auth/status'),
        headersAll: const <String, List<String>>{
          'remote-user': <String>['concurrent-second'],
        },
        remoteAddress: '10.0.0.1',
      ),
    );
    expect(secondConflictTriggered, isTrue);
    expect(winningSecondUser, isNotNull);
    expect(secondAuth.user.id, winningSecondUser!.id);
  });
}

final class _FakeHttpConnectionInfo implements HttpConnectionInfo {
  _FakeHttpConnectionInfo(this.remoteAddress);

  @override
  final InternetAddress remoteAddress;

  @override
  int get localPort => 8080;

  @override
  int get remotePort => 54321;
}
