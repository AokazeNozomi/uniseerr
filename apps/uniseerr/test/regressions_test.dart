import 'dart:async';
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

import 'test_support.dart';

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
    tempDir = createPackageTestTempDir('uniseerr_regressions_');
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
    expect(identical(cover, notify), isFalse);
    expect(identical(cover, oidc), isFalse);

    final customCoverStore = CoverStore(
      configDir: tempDir.path,
      database: UniseerrDatabase.inMemory(),
      maxImageBytes: 2 * 1024 * 1024,
    );
    addTearDown(customCoverStore.close);
    expect(customCoverStore.maxImageBytes, 2 * 1024 * 1024);
  });

  test('CoverStore.fetchByToken recovers from PathNotFoundException during concurrent eviction', () async {
    final database = UniseerrDatabase.inMemory();
    var fetchCount = 0;
    var evictedMidRead = false;
    final store = CoverStore(
      configDir: tempDir.path,
      database: database,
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
      mediaId: CanonicalMediaId(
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
      config: UniseerrConfig(
        configDir: tempDir.path,
        tmdbApiKey: 'tmdb-key',
        anilistEnabled: false,
      ),
      database: database,
      metadataHttpClient: MockClient((request) async {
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
      internalHttpClient: MockClient((request) async {
        inkarrCalls += 1;
        return http.Response('unexpected', 500);
      }),
    );
    addTearDown(app.close);

    database.instances.createInstance(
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
        mediaId: CanonicalMediaId(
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

    database.settings.set('enabledDomains', 'manga');
    await expectLater(
      () => app.discoverService.getItemDetail(
        mediaId: CanonicalMediaId(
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
        ..instances.createInstance(
          id: 'jellyfin-1',
          kind: ServiceInstanceKind.jellyfin,
          name: 'Jellyfin',
          baseUrl: 'http://jellyfin:8096',
          apiKey: 'jf-key',
          mediaTypes: const <MediaType>[MediaType.movie],
        );
      final integration = IntegrationService(
        database: database,
        httpClient: MockClient((request) async {
          return http.Response(
            jsonEncode(<String, Object?>{
              'Items': <Map<String, Object?>>[
                <String, Object?>{
                  'Id': 'jf-bad',
                  'Name': '   ',
                  'Type': 'Movie',
                  'ProviderIds': <String, Object?>{'Tmdb': '100'},
                },
                <String, Object?>{
                  'Id': 'jf-good',
                  'Name': 'Valid Movie',
                  'Type': 'Movie',
                  'ProviderIds': <String, Object?>{'Tmdb': '200'},
                },
              ],
            }),
            200,
          );
        }),
      );
      final coverStore = CoverStore(
        configDir: tempDir.path,
        database: database,
      );
      final logger = Logger('test.library_sync')
        ..onRecord.listen((record) => warnings.add(record.message));
      final syncService = LibrarySyncService(
        database: database,
        coverStore: coverStore,
        httpClient: integration.httpClient,
        logger: logger,
      );
      addTearDown(coverStore.close);
      addTearDown(database.close);

      final summary = await syncService.syncAll();
      expect(summary['synced'], 1);
      expect(
        database.library.getLibraryItem(
          CanonicalMediaId(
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
      ..settings.set('allowAdultContent', 'true')
      ..settings.set('sfwWebhookUrl', 'https://hooks.example.com/sfw')
      ..instances.createInstance(
        id: 'radarr-1',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr',
        baseUrl: 'http://radarr:7878',
        apiKey: 'r-key',
        mediaTypes: const <MediaType>[MediaType.movie],
      )
      ..instances.createInstance(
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

    final adminAdult = database.users.createInitialAdmin(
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

    final pendingMovie = database.requests.createMediaRequest(
      mediaId: CanonicalMediaId(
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
    expect(
      database.requests.getMediaRequestById(pendingMovie.id)!.isAdult,
      isFalse,
    );

    final doneMovie = database.requests.createMediaRequest(
      mediaId: CanonicalMediaId(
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
    expect(
      database.requests.getMediaRequestById(doneMovie.id)!.isAdult,
      isFalse,
    );
  });

  test('Admin routes reject wrong-typed JSON fields with 400', () async {
    final database = UniseerrDatabase.inMemory();
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path),
      database: database,
    );
    addTearDown(app.close);

    final admin = database.users.createInitialAdmin(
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
  });

  test('DiscoverService.getItemDetail returns domain_disabled before adult_policy_denied', () async {
    final database = UniseerrDatabase.inMemory();
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, anilistEnabled: false),
      database: database,
    );
    addTearDown(app.close);

    final adultMovie = CanonicalMediaId(
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      externalId: '505',
    );
    database.library.upsertLibraryItem(
      id: adultMovie,
      title: 'Hidden Adult Movie',
      isAdult: true,
    );
    database.settings.set('enabledDomains', 'manga');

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
    final movieId = CanonicalMediaId(
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      externalId: '42',
    );
    database.library.upsertLibraryItem(
      id: movieId,
      title: 'Previously SFW Movie',
      isAdult: false,
    );

    var upstreamCalled = false;
    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        tmdbApiKey: 'tmdb-key',
        anilistEnabled: false,
      ),
      database: database,
      metadataHttpClient: MockClient((request) async {
        upstreamCalled = true;
        // Simulate concurrent adult ratchet while upstream fetch is in flight.
        database.library.ratchetLibraryItemAdult(movieId);
        return http.Response(
          jsonEncode(<String, Object?>{
            'id': 42,
            'title': 'Previously SFW Movie',
            'adult': false,
          }),
          200,
        );
      }),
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
          winningFirstUser = database.users.createInitialAdmin(
            username: username,
            displayName: 'Winning First',
          );
        } else if (username == 'concurrent-second' && attempt == 0) {
          secondConflictTriggered = true;
          winningSecondUser = database.users.createUser(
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

  test(
    'preserves leading and trailing whitespace in passwords on setup and login',
    () async {
      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          publicBaseUrl: 'https://uniseerr.example.com',
        ),
        database: UniseerrDatabase.inMemory(),
        passwordHasher: FakePasswordHasher(),
      );
      addTearDown(app.close);

      const passwordWithSpaces = '  strong password  ';
      const headers = <String, String>{
        'origin': 'https://uniseerr.example.com',
        'content-type': 'application/json',
      };
      final setupResp = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('https://uniseerr.example.com/api/v1/auth/setup'),
          headers: headers,
          body: jsonEncode(<String, Object?>{
            'username': 'admin',
            'password': passwordWithSpaces,
          }),
        ),
      );
      expect(setupResp.statusCode, 201);

      final trimmedLogin = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('https://uniseerr.example.com/api/v1/auth/login'),
          headers: headers,
          body: jsonEncode(<String, Object?>{
            'username': 'admin',
            'password': passwordWithSpaces.trim(),
          }),
        ),
      );
      expect(trimmedLogin.statusCode, 401);

      final exactLogin = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('https://uniseerr.example.com/api/v1/auth/login'),
          headers: headers,
          body: jsonEncode(<String, Object?>{
            'username': 'admin',
            'password': passwordWithSpaces,
          }),
        ),
      );
      expect(exactLogin.statusCode, 200);
    },
  );

  test('detects percent-encoded adult cover tokens and rejects percent signs in request coverUrl', () async {
    final database = UniseerrDatabase.inMemory()
      ..settings.set('allowAdultContent', 'true');
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, allowAdultContent: true),
      database: database,
    );
    addTearDown(app.close);

    final memberSfw = database.users.createUser(
      username: 'sfw',
      displayName: 'SFW',
      allowAdult: false,
    );
    final memberSfwKey =
        app.authService.createPersonalApiKey(user: memberSfw, name: 'k')['key']
            as String;
    final adultToken = await app.coverStore.storeCoverBytes(
      mediaId: CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'retail',
        externalId: 'RJ1',
      ),
      isAdult: true,
      bytes: _validPng,
    );
    final encodedFirstChar =
        '%${adultToken.codeUnitAt(0).toRadixString(16).padLeft(2, '0')}';
    final encodedToken = '$encodedFirstChar${adultToken.substring(1)}';
    expect(
      app.coverStore.isCoverUrlAdult('/api/v1/covers/token/$encodedToken'),
      isTrue,
    );

    final resp = await app.handler(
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
          'externalId': '12',
          'title': 'Encoded Cover',
          'isAdult': false,
          'coverUrl': '/api/v1/covers/token/$encodedToken',
        }),
      ),
    );
    expect(resp.statusCode, 400);

    for (final bypassedUrl in <String>[
      '/api/v1/covers/./token/$adultToken',
      '/api/v1/covers//token/$adultToken',
    ]) {
      expect(app.coverStore.isCoverUrlAdult(bypassedUrl), isTrue);
      final bypassedResp = await app.handler(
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
            'externalId': '13',
            'title': 'Bypass Cover',
            'isAdult': false,
            'coverUrl': bypassedUrl,
          }),
        ),
      );
      expect(bypassedResp.statusCode, 400, reason: bypassedUrl);
    }

    final canonicalAdultId = CanonicalMediaId(
      mediaType: MediaType.manga,
      providerId: 'custom',
      externalId: 'ns:item:42',
    );
    database.library.upsertLibraryItem(
      id: canonicalAdultId,
      title: 'Namespaced Adult Work',
      isAdult: true,
    );
    const encodedCanonicalCoverUrl =
        '/api/v1/covers/manga/custom/ns%3Aitem%3A42';
    expect(app.coverStore.isCoverUrlAdult(encodedCanonicalCoverUrl), isTrue);

    final sfwCanonicalResp = await app.handler(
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
          'externalId': '14',
          'title': 'Canonical SFW Attempt',
          'isAdult': false,
          'coverUrl': encodedCanonicalCoverUrl,
        }),
      ),
    );
    expect(sfwCanonicalResp.statusCode, 403);

    final memberAdult = database.users.createUser(
      username: 'adult',
      displayName: 'Adult',
      allowAdult: true,
    );
    final memberAdultKey =
        app.authService.createPersonalApiKey(
              user: memberAdult,
              name: 'ka',
            )['key']
            as String;
    final adultCanonicalResp = await app.handler(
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
          'externalId': '15',
          'title': 'Canonical Adult Accepted',
          'isAdult': false,
          'coverUrl': encodedCanonicalCoverUrl,
        }),
      ),
    );
    expect(adultCanonicalResp.statusCode, 201);
    expect(
      (jsonDecode(await adultCanonicalResp.readAsString())
          as Map<String, Object?>)['isAdult'],
      isTrue,
    );
  });

  test('rate-limits OIDC login per IP and scopes local username throttle to (clientIp, username)', () async {
    final now = DateTime.utc(2026, 12, 23, 21, 0);
    final fixture = SignedOidcFixture(
      issuerUrl: 'https://auth.example.com',
      clientId: 'uniseerr-client',
      clock: () => now,
    );
    final oidcClient = OidcClient(
      issuerUrl: fixture.issuerUrl,
      clientId: fixture.clientId,
      httpClient: fixture.createMockClient(),
      clock: () => now,
    );
    final oidcApp = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        authMode: AuthMode.oidc,
        publicBaseUrl: 'https://uniseerr.example.com',
        oidcIssuerUrl: fixture.issuerUrl,
        oidcClientId: fixture.clientId,
      ),
      database: UniseerrDatabase.inMemory(),
      oidcClient: oidcClient,
      oidcLoginRateLimiter: BoundedRateLimiter(
        maxRequests: 2,
        window: const Duration(minutes: 5),
        normalizeIpKeys: true,
        clock: () => now,
      ),
      directHostResolver: (request) => request.headers['x-test-ip'],
      clock: () => now,
    );
    addTearDown(() {
      oidcApp.close();
      oidcClient.close();
    });

    for (var attempt = 0; attempt < 2; attempt++) {
      final ok = await oidcApp.handler(
        shelf.Request(
          'GET',
          Uri.parse('https://uniseerr.example.com/api/v1/auth/oidc/login'),
          headers: const <String, String>{'x-test-ip': '203.0.113.10'},
        ),
      );
      expect(ok.statusCode, 302);
    }
    final limited = await oidcApp.handler(
      shelf.Request(
        'GET',
        Uri.parse('https://uniseerr.example.com/api/v1/auth/oidc/login'),
        headers: const <String, String>{'x-test-ip': '203.0.113.10'},
      ),
    );
    expect(limited.statusCode, 429);

    final localDb = UniseerrDatabase.inMemory();
    final localApp = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        publicBaseUrl: 'https://uniseerr.example.com',
      ),
      database: localDb,
      passwordHasher: FakePasswordHasher(),
      loginRateLimiter: BoundedRateLimiter(
        maxRequests: 2,
        window: const Duration(minutes: 5),
        normalizeIpKeys: true,
        clock: () => now,
      ),
      directHostResolver: (request) => request.headers['x-test-ip'],
      clock: () => now,
    );
    addTearDown(localApp.close);

    final passwordHash = await localApp.authService.passwordHasher.hash(
      'correct-password-123',
    );
    localDb.users.createInitialAdmin(
      username: 'alice',
      displayName: 'Alice',
      passwordHash: passwordHash,
      now: now,
    );

    // Exhaust failures for alice from IP A.
    for (var attempt = 0; attempt < 2; attempt++) {
      final fail = await localApp.handler(
        shelf.Request(
          'POST',
          Uri.parse('https://uniseerr.example.com/api/v1/auth/login'),
          headers: const <String, String>{
            'origin': 'https://uniseerr.example.com',
            'content-type': 'application/json',
            'x-test-ip': '198.51.100.1',
          },
          body: jsonEncode(<String, Object?>{
            'username': 'alice',
            'password': 'wrong-password-123',
          }),
        ),
      );
      expect(fail.statusCode, 401);
    }

    // IP B must NOT be locked out by IP A's failures against alice.
    final ipBSuccess = await localApp.handler(
      shelf.Request(
        'POST',
        Uri.parse('https://uniseerr.example.com/api/v1/auth/login'),
        headers: const <String, String>{
          'origin': 'https://uniseerr.example.com',
          'content-type': 'application/json',
          'x-test-ip': '198.51.100.2',
        },
        body: jsonEncode(<String, Object?>{
          'username': 'alice',
          'password': 'correct-password-123',
        }),
      ),
    );
    expect(ipBSuccess.statusCode, 200);
  });

  test('rejects read-only targets without consuming quota, honors approve targetInstanceId, and adjusts approved notification title', () async {
    final notifications = <Map<String, Object?>>[];
    final database = UniseerrDatabase.inMemory()
      ..settings.set('sfwWebhookUrl', 'https://hooks.example.com/sfw')
      ..instances.createInstance(
        id: 'jellyfin-1',
        kind: ServiceInstanceKind.jellyfin,
        name: 'Jellyfin',
        baseUrl: 'http://jellyfin:8096',
        mediaTypes: const <MediaType>[MediaType.movie],
      )
      ..instances.createInstance(
        id: 'radarr-1',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr',
        baseUrl: 'http://radarr:7878',
        apiKey: 'r-key',
        defaultRootFolder: '/movies',
        defaultQualityProfileId: 1,
        mediaTypes: const <MediaType>[MediaType.movie],
      );
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path),
      database: database,
      internalHttpClient: MockClient((request) async {
        if (request.url.host == 'radarr' &&
            request.url.path == '/api/v3/movie' &&
            request.method == 'POST') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'id': 88,
              'title': 'Target Movie',
              'tmdbId': 456,
              'monitored': true,
              'hasFile': false,
            }),
            201,
          );
        }
        return http.Response('unexpected', 500);
      }),
      notificationHttpClient: MockClient((request) async {
        notifications.add(jsonDecode(request.body) as Map<String, Object?>);
        return http.Response('ok', 200);
      }),
    );
    addTearDown(app.close);

    final admin = database.users.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
    );
    final member = database.users.createUser(
      username: 'member',
      displayName: 'Member',
      quotaLimit: 1,
    );
    final adminKey =
        app.authService.createPersonalApiKey(user: admin, name: 'a')['key']
            as String;
    final memberKey =
        app.authService.createPersonalApiKey(user: member, name: 'm')['key']
            as String;

    // Read-only target rejected in createRequest without consuming quota (admin)
    // and forbidden for non-admin callers.
    final memberOverrideResp = await app.handler(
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
          'externalId': '456',
          'title': 'Target Movie',
          'isAdult': false,
          'targetInstanceId': 'jellyfin-1',
        }),
      ),
    );
    expect(memberOverrideResp.statusCode, 403);
    expect(app.authService.countUserQuotaUsed(member), 0);

    final readOnlyCreate = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/requests'),
        headers: <String, String>{
          'x-api-key': adminKey,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{
          'mediaType': 'movie',
          'providerId': 'tmdb',
          'externalId': '456',
          'title': 'Target Movie',
          'isAdult': false,
          'targetInstanceId': 'jellyfin-1',
        }),
      ),
    );
    expect(readOnlyCreate.statusCode, 400);
    expect(app.authService.countUserQuotaUsed(member), 0);

    // Valid member request (pending), then read-only approve target fails (400),
    // then valid approve targetInstanceId in body dispatches to radarr-1.
    final pendingResp = await app.handler(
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
          'externalId': '456',
          'title': 'Target Movie',
          'isAdult': false,
        }),
      ),
    );
    expect(pendingResp.statusCode, 201);
    final reqId =
        (jsonDecode(await pendingResp.readAsString()) as Map)['id'] as String;

    final readOnlyApprove = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/requests/$reqId/approve'),
        headers: <String, String>{
          'x-api-key': adminKey,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{'targetInstanceId': 'jellyfin-1'}),
      ),
    );
    expect(readOnlyApprove.statusCode, 400);

    final routedApprove = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/requests/$reqId/approve'),
        headers: <String, String>{
          'x-api-key': adminKey,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{'targetInstanceId': 'radarr-1'}),
      ),
    );
    expect(routedApprove.statusCode, 200);
    final approvedJson =
        jsonDecode(await routedApprove.readAsString()) as Map<String, Object?>;
    expect(approvedJson['fulfillmentInstanceId'], 'radarr-1');
    expect(approvedJson['status'], 'queued');

    // Auto-approved request with no matching instance notifies "Request approved:", not "Request submitted:".
    notifications.clear();
    final awaiting = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/requests'),
        headers: <String, String>{
          'x-api-key': adminKey,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{
          'mediaType': 'manga',
          'providerId': 'anilist',
          'externalId': '999',
          'title': 'Unrouted Manga',
          'isAdult': false,
        }),
      ),
    );
    expect(awaiting.statusCode, 201);
    expect(
      (jsonDecode(await awaiting.readAsString()) as Map)['status'],
      'approved',
    );
    expect(notifications.single['title'], 'Request approved: Unrouted Manga');
  });

  test('fails closed with 400 on invalid query params, instance field types, and blank webhook settings', () async {
    final database = UniseerrDatabase.inMemory()
      ..instances.createInstance(
        id: 'radarr-1',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr',
        baseUrl: 'http://radarr:7878',
      );
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path),
      database: database,
    );
    addTearDown(app.close);

    final admin = database.users.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
    );
    final headers = <String, String>{
      'x-api-key':
          app.authService.createPersonalApiKey(user: admin, name: 'k')['key']
              as String,
      'content-type': 'application/json',
    };

    for (final (method, targetPath, body) in <(String, String, Object?)>[
      ('GET', '/api/v1/library?mediaType=bogus', null),
      ('GET', '/api/v1/discover?page=abc', null),
      ('GET', '/api/v1/catalog/browse?limit=0', null),
      ('GET', '/api/v1/catalog/browse?limit=abc', null),
      ('PATCH', '/api/v1/settings', <String, Object?>{'sfwWebhookUrl': ''}),
      ('PATCH', '/api/v1/settings', <String, Object?>{'sfwWebhookUrl': null}),
      (
        'PATCH',
        '/api/v1/instances/radarr-1',
        <String, Object?>{'enabled': 'yes'},
      ),
      ('PATCH', '/api/v1/instances/radarr-1', <String, Object?>{'apiKey': 123}),
      (
        'PATCH',
        '/api/v1/instances/radarr-1',
        <String, Object?>{'publicUrl': '   '},
      ),
      (
        'PATCH',
        '/api/v1/instances/radarr-1',
        <String, Object?>{'defaultRootFolder': '   '},
      ),
    ]) {
      final resp = await app.handler(
        shelf.Request(
          method,
          Uri.parse('http://localhost:8080$targetPath'),
          headers: headers,
          body: body == null ? null : jsonEncode(body),
        ),
      );
      expect(
        resp.statusCode,
        400,
        reason: 'Expected 400 for $method $targetPath $body',
      );
    }

    final decodedPatch = await app.handler(
      shelf.Request(
        'PATCH',
        Uri.parse('http://localhost:8080/api/v1/instances/radarr%2D1'),
        headers: headers,
        body: jsonEncode(<String, Object?>{'name': 'Decoded Radarr'}),
      ),
    );
    expect(decodedPatch.statusCode, 200);
    expect(
      database.instances.getInstanceById('radarr-1')!.name,
      'Decoded Radarr',
    );
  });

  test('escapes discover cache keys against colon collisions and ignores blank provider IDs during sync', () async {
    final queriedProviders = <String?>[];
    final database = UniseerrDatabase.inMemory()
      ..instances.createInstance(
        id: 'scryer-1',
        kind: ServiceInstanceKind.scryer,
        name: 'Scryer',
        baseUrl: 'http://scryer:8080',
        apiKey: 'sc-key',
      )
      ..instances.createInstance(
        id: 'jellyfin-1',
        kind: ServiceInstanceKind.jellyfin,
        name: 'Jellyfin',
        baseUrl: 'http://jellyfin:8096',
        apiKey: 'jf-key',
      );
    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        tmdbApiKey: 'tmdb-key',
        anilistEnabled: false,
      ),
      database: database,
      metadataHttpClient: MockClient((request) async {
        queriedProviders.add(request.url.queryParameters['query']);
        return http.Response('{"results":[]}', 200);
      }),
      internalHttpClient: MockClient((request) async {
        if (request.url.host == 'scryer' && request.url.path == '/graphql') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'data': <String, Object?>{
                'titles': <String, Object?>{
                  'hasMore': false,
                  'totalCount': 2,
                  'items': <Map<String, Object?>>[
                    <String, Object?>{
                      'id': 'sc-1',
                      'name': 'Blank Provider Ids',
                      'facet': 'SERIES',
                      'monitored': true,
                      'sizeBytes': 2048,
                      'episodesOnDisk': 1,
                      'episodesOwned': 1,
                      'externalIds': <Map<String, Object?>>[
                        <String, Object?>{'source': 'anilist', 'value': '  '},
                        <String, Object?>{'source': 'tmdb', 'value': ''},
                      ],
                    },
                    <String, Object?>{
                      'id': 'sc-unowned',
                      'name': 'Monitored Only Title',
                      'facet': 'ANIME',
                      'monitored': true,
                      'sizeBytes': 0,
                      'episodesOnDisk': 0,
                      'episodesOwned': 0,
                      'externalIds': <Map<String, Object?>>[
                        <String, Object?>{
                          'source': 'anilist',
                          'value': '99999',
                        },
                      ],
                    },
                  ],
                },
              },
            }),
            200,
          );
        }
        if (request.url.host == 'jellyfin' && request.url.path == '/Items') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'Items': <Map<String, Object?>>[
                <String, Object?>{
                  'Id': 'jf-1',
                  'Name': 'Blank JF Ids',
                  'Type': 'Movie',
                  'ProviderIds': <String, Object?>{'Tmdb': '', 'Tvdb': '   '},
                },
              ],
            }),
            200,
          );
        }
        return http.Response('[]', 200);
      }),
    );
    addTearDown(app.close);

    await app.discoverService.browseCatalog(
      providerId: 'tmdb',
      query: 'a:1',
      page: 1,
      limit: 24,
      serverAllowAdult: false,
      userAllowAdult: false,
    );
    await app.discoverService.browseCatalog(
      providerId: 'tmdb',
      query: 'a',
      page: 1,
      limit: 24,
      serverAllowAdult: false,
      userAllowAdult: false,
    );
    expect(queriedProviders, const <String?>['a:1', 'a']);

    await app.librarySyncService.syncAll();
    expect(
      database.library.getLibraryItem(
        CanonicalMediaId(
          mediaType: MediaType.tv,
          providerId: 'scryer',
          externalId: 'sc-1',
        ),
      ),
      isNull,
    );
    expect(
      database.library.getLibraryItem(
        CanonicalMediaId(
          mediaType: MediaType.anime,
          providerId: 'anilist',
          externalId: '99999',
        ),
      ),
      isNull,
    );
    expect(
      database.library.getLibraryItem(
        CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'jellyfin',
          externalId: 'jf-1',
        ),
      ),
      isNotNull,
    );
  });

  test('removed library extras routes return 404', () async {
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path),
      database: UniseerrDatabase.inMemory(),
    );
    addTearDown(app.close);

    for (final targetPath in const <String>[
      '/api/v1/library/bogus/prov/ext/extras',
      '/api/v1/library/bogus/prov/ext/extras/file',
      '/api/v1/library/malformed-key/extras',
      '/api/v1/library/malformed-key/extras/file',
    ]) {
      final resp = await app.handler(
        shelf.Request('GET', Uri.parse('http://localhost:8080$targetPath')),
      );
      expect(resp.statusCode, 404, reason: 'Expected 404 for $targetPath');
    }
  });

  test('Scryer blank titleId does not fail _markSubmitted during auto-approved dispatch', () async {
    final database = UniseerrDatabase.inMemory()
      ..instances.createInstance(
        id: 'scryer-1',
        kind: ServiceInstanceKind.scryer,
        name: 'Scryer',
        baseUrl: 'http://scryer:8080',
        apiKey: 'sc-key',
        mediaTypes: const <MediaType>[MediaType.anime],
      );
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path),
      database: database,
      internalHttpClient: MockClient((request) async {
        if (request.url.host == 'scryer' && request.url.path == '/graphql') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'data': <String, Object?>{
                'addTitleAndQueueDownload': <String, Object?>{
                  'title': <String, Object?>{'id': '   ', 'name': 'Test Anime'},
                  'downloadJobId': 'job-1',
                },
              },
            }),
            200,
          );
        }
        return http.Response('unexpected', 500);
      }),
    );
    addTearDown(app.close);

    final admin = database.users.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
    );
    final created = await app.requestService.createRequest(
      requester: admin,
      serverAllowAdult: false,
      payload: const <String, Object?>{
        'mediaType': 'anime',
        'providerId': 'anilist',
        'externalId': '12345',
        'title': 'Test Anime',
        'isAdult': false,
      },
    );
    expect(created['status'], 'queued');
    expect(
      database.requests
          .getMediaRequestById(int.parse(created['id'] as String))!
          .remoteRequestId,
      isNull,
    );
  });

  test('IntegrationService.updateInstance rejects conflicting values when clear flags are true', () async {
    final database = UniseerrDatabase.inMemory()
      ..instances.createInstance(
        id: 'radarr-1',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr',
        baseUrl: 'http://radarr:7878',
        apiKey: 'existing-key',
        webhookSecret: 'existing-secret',
        publicUrl: 'https://radarr.example.com',
        defaultRootFolder: '/movies',
      );
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path),
      database: database,
    );
    addTearDown(app.close);

    final admin = database.users.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
    );
    final headers = <String, String>{
      'x-api-key':
          app.authService.createPersonalApiKey(user: admin, name: 'k')['key']
              as String,
      'content-type': 'application/json',
    };

    for (final payload in const <Map<String, Object?>>[
      <String, Object?>{'clearApiKey': true, 'apiKey': 'new'},
      <String, Object?>{'clearApiKey': true, 'apiKey': 123},
      <String, Object?>{'clearWebhookSecret': true, 'webhookSecret': 'new'},
      <String, Object?>{'clearWebhookSecret': true, 'webhookSecret': true},
      <String, Object?>{
        'clearPublicUrl': true,
        'publicUrl': 'https://other.example.com',
      },
      <String, Object?>{'clearPublicUrl': true, 'publicUrl': 42},
      <String, Object?>{
        'clearDefaultRootFolder': true,
        'defaultRootFolder': '/other',
      },
      <String, Object?>{'clearDefaultRootFolder': true, 'defaultRootFolder': 7},
      <String, Object?>{
        'clearDefaultQualityProfileId': true,
        'defaultQualityProfileId': 3,
      },
      <String, Object?>{
        'clearDefaultQualityProfileId': true,
        'defaultQualityProfileId': '3',
      },
    ]) {
      final resp = await app.handler(
        shelf.Request(
          'PATCH',
          Uri.parse('http://localhost:8080/api/v1/instances/radarr-1'),
          headers: headers,
          body: jsonEncode(payload),
        ),
      );
      expect(resp.statusCode, 400, reason: 'Expected 400 for $payload');
    }
  });

  test('per-(ip, username) failed-attempt throttle locks after 5 failures without affecting second user and clears on success', () async {
    final now = DateTime.utc(2026, 12, 23, 21, 0);
    final hasher = _CountingPasswordHasher();
    final database = UniseerrDatabase.inMemory();
    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        publicBaseUrl: 'https://uniseerr.example.com',
      ),
      database: database,
      passwordHasher: hasher,
      directHostResolver: (request) => request.headers['x-test-ip'],
      clock: () => now,
    );
    addTearDown(app.close);

    final passwordHash = await hasher.hash('correct-password-123');
    database
      ..users.createInitialAdmin(
        username: 'alice',
        displayName: 'Alice',
        passwordHash: passwordHash,
        now: now,
      )
      ..users.createUser(
        username: 'bob',
        displayName: 'Bob',
        passwordHash: passwordHash,
        now: now,
      )
      ..users.createUser(
        username: 'carol',
        displayName: 'Carol',
        passwordHash: passwordHash,
        now: now,
      );

    Future<shelf.Response> postLogin(
      String ip,
      String user,
      String pass,
    ) async {
      return app.handler(
        shelf.Request(
          'POST',
          Uri.parse('https://uniseerr.example.com/api/v1/auth/login'),
          headers: <String, String>{
            'origin': 'https://uniseerr.example.com',
            'content-type': 'application/json',
            'x-test-ip': ip,
          },
          body: jsonEncode(<String, Object?>{
            'username': user,
            'password': pass,
          }),
        ),
      );
    }

    for (var attempt = 0; attempt < 5; attempt++) {
      final fail = await postLogin('198.51.100.1', 'alice', 'wrong-password');
      expect(fail.statusCode, 401);
    }
    final callsBeforeLockout = hasher.verifyWithDummyTimingCalls;
    final locked = await postLogin(
      '198.51.100.1',
      'alice',
      'correct-password-123',
    );
    expect(locked.statusCode, 429);
    expect(hasher.verifyWithDummyTimingCalls, callsBeforeLockout);

    final bobOk = await postLogin(
      '198.51.100.1',
      'bob',
      'correct-password-123',
    );
    expect(bobOk.statusCode, 200);

    for (var attempt = 0; attempt < 3; attempt++) {
      expect(
        (await postLogin('198.51.100.2', 'carol', 'wrong-password')).statusCode,
        401,
      );
    }
    expect(
      (await postLogin(
        '198.51.100.2',
        'carol',
        'correct-password-123',
      )).statusCode,
      200,
    );
    for (var attempt = 0; attempt < 3; attempt++) {
      expect(
        (await postLogin('198.51.100.2', 'carol', 'wrong-password')).statusCode,
        401,
      );
    }
  });

  test('AdminService.updateSettings is atomic, injects clock into updateUser, and IntegrationService.updateInstance ratchets all adult records & CoverStore', () async {
    final fixedNow = DateTime.utc(2026, 12, 29, 11, 30);
    final database = UniseerrDatabase.inMemory()
      ..instances.createInstance(
        id: 'inkarr-flip',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr Flip',
        baseUrl: 'http://inkarr-flip:8081',
        mediaTypes: const <MediaType>[MediaType.manga],
        isAdult: false,
      );
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path),
      database: database,
      clock: () => fixedNow,
    );
    addTearDown(app.close);

    final admin = database.users.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
      allowAdult: true,
      now: fixedNow.subtract(const Duration(hours: 2)),
    );

    // 1. Atomic updateSettings: valid allowAdultContent + invalid sfwWebhookUrl writes nothing.
    expect(database.settings.get('allowAdultContent'), isNull);
    expect(
      () => app.adminService.updateSettings(<String, Object?>{
        'allowAdultContent': true,
        'enabledDomains': const <String>['movie'],
        'defaultQuota': 5,
        'sfwWebhookUrl': 'http://127.0.0.1/hook',
      }),
      throwsA(isA<ValidationError>()),
    );
    expect(database.settings.get('allowAdultContent'), isNull);
    expect(database.settings.get('enabledDomains'), isNull);
    expect(database.settings.get('defaultQuota'), isNull);

    // 2. Clock injected into AdminService.updateUser.
    final updatedUser = app.adminService.updateUser(
      admin: admin,
      userId: admin.id,
      body: const <String, Object?>{'displayName': 'Admin Updated'},
    );
    expect(updatedUser['displayName'], 'Admin Updated');
    expect(database.users.getUserById(admin.id)!.updatedAt, fixedNow);

    // 3. IntegrationService.updateInstance ratchets CoverStore tokens as well as DB rows.
    final mediaId = CanonicalMediaId(
      mediaType: MediaType.manga,
      providerId: 'retail',
      externalId: 'RJ999111',
    );
    database.requests.createMediaRequest(
      mediaId: mediaId,
      title: 'Pending For Flip',
      isAdult: false,
      status: RequestStatus.pending,
      options: const <String, Object?>{'targetInstanceId': 'inkarr-flip'},
      now: fixedNow,
    );
    final coverUrl = app.coverStore.registerCover(
      mediaId: mediaId,
      isAdult: false,
      remoteUrl: 'https://$testCoverHost/rj999111.jpg',
    );
    final token = CoverStore.extractTokenFromUrl(coverUrl)!;
    expect(app.coverStore.isTokenAdult(token), isFalse);

    app.integrationService.updateInstance(
      'inkarr-flip',
      const <String, Object?>{'isAdult': true},
    );
    expect(app.coverStore.isTokenAdult(token), isTrue);
  });

  test('cover route preserves private no-store header and docs routes cache openapi and block symlinks', () async {
    final staticDir = Directory(path.join(tempDir.path, 'static'));
    final swaggerDir = Directory(path.join(staticDir.path, 'swagger-ui'))
      ..createSync(recursive: true);
    final outsideFile = File(path.join(tempDir.path, 'secret.css'))
      ..writeAsStringSync('body { color: red; }');
    final openApiFile = File(path.join(tempDir.path, 'openapi.yaml'))
      ..writeAsStringSync(
        'openapi: 3.1.0\ninfo:\n  title: v1\n  version: 1.0.0\npaths: {}\n',
      );
    try {
      Link(path.join(swaggerDir.path, 'swagger-ui.css'))
          .createSync(outsideFile.path);
    } on FileSystemException {
      // On Windows without symlink privilege, skip only the symlink creation check below.
    }

    final database = UniseerrDatabase.inMemory();
    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        staticDir: staticDir.path,
      ),
      database: database,
      openApiPath: openApiFile.path,
    );
    addTearDown(app.close);

    final admin = database.users.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
    );
    final apiKey =
        app.authService.createPersonalApiKey(user: admin, name: 'k')['key']
            as String;

    // 1. Cover route preserves explicit `private, no-store` header.
    final mediaId = CanonicalMediaId(
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      externalId: '555001',
    );
    final token = await app.coverStore.storeCoverBytes(
      mediaId: mediaId,
      isAdult: false,
      bytes: _validPng,
    );
    final coverResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8080/api/v1/covers/token/$token'),
        headers: <String, String>{'x-api-key': apiKey},
      ),
    );
    expect(coverResp.statusCode, 200);
    expect(coverResp.headers['cache-control'], 'private, no-store');

    // 2. OpenAPI spec is cached in memory after first read.
    final firstSpec = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8080/api-docs/openapi.yaml'),
        headers: <String, String>{'x-api-key': apiKey},
      ),
    );
    expect(firstSpec.statusCode, 200);
    final firstBody = await firstSpec.readAsString();
    expect(firstBody, contains('title: v1'));
    openApiFile.writeAsStringSync(
      'openapi: 3.1.0\ninfo:\n  title: v2\n  version: 2.0.0\npaths: {}\n',
    );
    final secondSpec = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8080/api-docs/openapi.yaml'),
        headers: <String, String>{'x-api-key': apiKey},
      ),
    );
    expect(secondSpec.statusCode, 200);
    expect(await secondSpec.readAsString(), contains('title: v1'));

    // 3. Symlinked swagger-ui asset is rejected if symlink exists.
    final linkPath = path.join(swaggerDir.path, 'swagger-ui.css');
    if (FileSystemEntity.typeSync(linkPath, followLinks: false) ==
        FileSystemEntityType.link) {
      final linkResp = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/swagger-ui/swagger-ui.css'),
          headers: <String, String>{'x-api-key': apiKey},
        ),
      );
      expect(linkResp.statusCode, isIn(<int>[400, 403, 404]));
    }
  });

  test('CoverStore skips unchanged index saves, serializes close with active save, and UniseerrApp.close stops portalScheduler', () async {
    final database = UniseerrDatabase.inMemory();
    var renameCalls = 0;
    final saveStarted = Completer<void>();
    final allowRename = Completer<void>();
    final store = CoverStore(
      configDir: tempDir.path,
      database: database,
      indexSaveDebounce: Duration.zero,
      beforeRenameIndexFile: (_) async {
        renameCalls += 1;
        if (!saveStarted.isCompleted) {
          saveStarted.complete();
        }
        await allowRename.future;
      },
    );

    final media1 = CanonicalMediaId(
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      externalId: '111',
    );
    final media2 = CanonicalMediaId(
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      externalId: '222',
    );
    store.registerCover(
      mediaId: media1,
      isAdult: false,
      remoteUrl: 'https://$testCoverHost/111.jpg',
    );
    // Identical metadata registration must not enqueue an extra save.
    store.registerCover(
      mediaId: media1,
      isAdult: false,
      remoteUrl: 'https://$testCoverHost/111.jpg',
    );
    await saveStarted.future;
    final pending = store.pendingIndexSave!;
    expect(renameCalls, 1);

    // Mutate while async save is paused, then close: close must NOT race with the active save.
    final token2 = CoverStore.extractTokenFromUrl(
      store.registerCover(
        mediaId: media2,
        isAdult: false,
        remoteUrl: 'https://$testCoverHost/222.jpg',
      ),
    )!;
    store.close();
    final indexFile = File(path.join(store.cacheDirectory.path, 'index.json'));
    expect(indexFile.existsSync(), isFalse);

    allowRename.complete();
    await pending;
    expect(indexFile.existsSync(), isTrue);
    final decoded =
        jsonDecode(indexFile.readAsStringSync()) as Map<String, Object?>;
    expect(decoded.containsKey(token2), isTrue);

    // Verify re-registering identical metadata after load does not mark index dirty or rewrite disk.
    final reopened = CoverStore(
      configDir: tempDir.path,
      database: database,
      indexSaveDebounce: Duration.zero,
    );
    indexFile.deleteSync();
    reopened.registerCover(
      mediaId: media2,
      isAdult: false,
      remoteUrl: 'https://$testCoverHost/222.jpg',
    );
    reopened.close();
    expect(indexFile.existsSync(), isFalse);

    // UniseerrApp.close() stops portalScheduler so subsequent ticks are no-ops.
    var syncHits = 0;
    final schedulerDb = UniseerrDatabase.inMemory()
      ..instances.createInstance(
        id: 'jf-close-check',
        kind: ServiceInstanceKind.jellyfin,
        name: 'Jellyfin',
        baseUrl: 'http://jf-close:8096',
        apiKey: 'jf-key',
      );
    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        librarySyncIntervalMinutes: 60,
        requestPollIntervalSeconds: 60,
      ),
      database: schedulerDb,
      internalHttpClient: MockClient((request) async {
        syncHits += 1;
        return http.Response('{}', 200);
      }),
    );
    app.portalScheduler.start();
    app.close();
    await app.portalScheduler.runLibrarySyncTick();
    await app.portalScheduler.runRequestPollTick();
    expect(syncHits, 0);
  });
}

final class _CountingPasswordHasher implements PasswordHasher {
  final FakePasswordHasher _inner = FakePasswordHasher();
  int verifyWithDummyTimingCalls = 0;

  @override
  Future<String> hash(String password) => _inner.hash(password);

  @override
  Future<bool> verify(String password, String encodedHash) =>
      _inner.verify(password, encodedHash);

  @override
  Future<bool> verifyWithDummyTiming({
    required String password,
    required String? storedHash,
  }) {
    verifyWithDummyTimingCalls += 1;
    return _inner.verifyWithDummyTiming(
      password: password,
      storedHash: storedHash,
    );
  }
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
