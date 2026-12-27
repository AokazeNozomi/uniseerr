import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as path;
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr/uniseerr.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';

Future<void> main() async {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('uniseerr_adult_test_');
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('Full Adult-Isolation Matrix', () {
    test('SFW user cannot access adult Discover, Search, Library, Watch Rules, Cover Proxy, or SFW Notification webhook', () async {
      final notificationsSent = <Map<String, Object?>>[];
      final mockNotifications = MockClient((request) async {
        notificationsSent.add(<String, Object?>{
          'url': request.url.toString(),
          'body': jsonDecode(request.body),
        });
        return http.Response('{"ok":true}', 200);
      });

      final mockTmdb = MockClient((request) async {
        final includeAdult = request.url.queryParameters['include_adult'];
        final results = <Map<String, Object?>>[
          <String, Object?>{
            'id': 100,
            'media_type': 'movie',
            'title': 'Safe Adventure',
            'adult': false,
            'poster_path': '/safe.jpg',
          },
          if (includeAdult == 'true')
            <String, Object?>{
              'id': 200,
              'media_type': 'movie',
              'title': 'Adult Secret',
              'adult': true,
              'poster_path': '/adult.jpg',
            },
        ];
        return http.Response(
          jsonEncode(<String, Object?>{'results': results}),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      });

      final database = UniseerrDatabase.inMemory();
      database
        ..setSetting('allowAdultContent', 'true')
        ..setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw')
        ..setSetting('adultWebhookUrl', 'https://hooks.example.com/adult');

      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          allowAdultContent: true,
        ),
        database: database,
        tmdbClient: TmdbClient(apiKey: 'test-tmdb-key', httpClient: mockTmdb),
        notificationHttpClient: mockNotifications,
        passwordHasher: FakePasswordHasher(),
      );
      addTearDown(app.close);

      final admin = database.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
        passwordHash: 'fake\$x',
        allowAdult: true,
      );
      final sfwUser = database.createUser(
        username: 'sfwuser',
        displayName: 'SFW User',
        role: UserRole.user,
        allowAdult: false,
      );
      final adultKey =
          app.authService.createPersonalApiKey(
                user: admin,
                name: 'adult',
              )['key']
              as String;
      final sfwKey =
          app.authService.createPersonalApiKey(
                user: sfwUser,
                name: 'sfw',
              )['key']
              as String;

      // Seed adult + SFW library items and cover tokens.
      const adultId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'retail',
        externalId: 'RJ999999',
      );
      const sfwId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'anilist',
        externalId: '12345',
      );
      database
        ..upsertLibraryItem(
          id: adultId,
          title: 'Adult Library Work',
          isAdult: true,
        )
        ..upsertLibraryItem(
          id: sfwId,
          title: 'SFW Library Work',
          isAdult: false,
        );
      final adultCoverToken = await app.coverStore.storeCoverBytes(
        mediaId: adultId,
        isAdult: true,
        bytes: validPngBytes,
      );
      final sfwCoverToken = await app.coverStore.storeCoverBytes(
        mediaId: sfwId,
        isAdult: false,
        bytes: validPngBytes,
      );

      // 1. Discover & Search: adult user populates adult cache first; SFW user never sees it!
      final adultDiscover = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/discover?mediaType=movie'),
          headers: <String, String>{'x-api-key': adultKey},
        ),
      );
      expect(await adultDiscover.readAsString(), contains('Adult Secret'));

      final sfwDiscover = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/discover?mediaType=movie'),
          headers: <String, String>{'x-api-key': sfwKey},
        ),
      );
      final sfwDiscoverBody = await sfwDiscover.readAsString();
      expect(sfwDiscoverBody, contains('Safe Adventure'));
      expect(sfwDiscoverBody, isNot(contains('Adult Secret')));

      final adultSearch = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/search?query=secret'),
          headers: <String, String>{'x-api-key': adultKey},
        ),
      );
      expect(await adultSearch.readAsString(), contains('Adult Secret'));

      final sfwSearch = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/search?query=secret'),
          headers: <String, String>{'x-api-key': sfwKey},
        ),
      );
      expect(await sfwSearch.readAsString(), isNot(contains('Adult Secret')));

      // 2. Library: SFW user sees only SFW item.
      final sfwLibrary = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/library'),
          headers: <String, String>{'x-api-key': sfwKey},
        ),
      );
      final sfwLibraryBody = await sfwLibrary.readAsString();
      expect(sfwLibraryBody, contains('SFW Library Work'));
      expect(sfwLibraryBody, isNot(contains('Adult Library Work')));

      // 3. Cover Proxy: SFW user gets 403 on adult cover token, 200 + sandbox CSP on SFW cover token.
      final sfwAdultCover = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'http://localhost:8080/api/v1/covers/token/$adultCoverToken',
          ),
          headers: <String, String>{'x-api-key': sfwKey},
        ),
      );
      expect(sfwAdultCover.statusCode, 403);

      final sfwOkCover = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/covers/token/$sfwCoverToken'),
          headers: <String, String>{'x-api-key': sfwKey},
        ),
      );
      expect(sfwOkCover.statusCode, 200);
      expect(
        sfwOkCover.headers['content-security-policy'],
        "default-src 'none'; sandbox",
      );
      expect(sfwOkCover.headers['x-content-type-options'], 'nosniff');

      // 4. Watch Rules: SFW user gets 403 creating adult rule; admin creates adult rule then global disable auto-pauses it!
      final sfwCreateAdultRule = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8080/api/v1/watch-rules'),
          headers: <String, String>{
            'x-api-key': sfwKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{
            'name': 'Blocked Adult Rule',
            'mediaType': 'manga',
            'providerId': 'retail',
            'query': 'test',
            'isAdult': true,
          }),
        ),
      );
      expect(sfwCreateAdultRule.statusCode, 403);

      final adminRule = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8080/api/v1/watch-rules'),
          headers: <String, String>{
            'x-api-key': adultKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{
            'name': 'Admin Adult Rule',
            'mediaType': 'manga',
            'providerId': 'retail',
            'query': 'test',
            'isAdult': true,
          }),
        ),
      );
      expect(adminRule.statusCode, 201);

      // 5. Adult request notification routes ONLY to adult webhook (never SFW webhook!).
      final adultReq = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8080/api/v1/requests'),
          headers: <String, String>{
            'x-api-key': adultKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{
            'mediaType': 'manga',
            'providerId': 'retail',
            'externalId': 'RJ777777',
            'title': 'Adult Notification Test',
            'isAdult': true,
          }),
        ),
      );
      expect(adultReq.statusCode, 201);
      expect(notificationsSent, hasLength(1));
      expect(
        notificationsSent.single['url'],
        'https://hooks.example.com/adult',
      );

      // 6. Disabling server allowAdultContent auto-pauses all adult watch rules!
      final disableAdult = await app.handler(
        shelf.Request(
          'PATCH',
          Uri.parse('http://localhost:8080/api/v1/settings'),
          headers: <String, String>{
            'x-api-key': adultKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{'allowAdultContent': false}),
        ),
      );
      expect(disableAdult.statusCode, 200);
      final allRules = database.listWatchRules();
      expect(allRules.single.enabled, isFalse);
      expect(allRules.single.autoPaused, isTrue);
    });
  });

  group('Request, CoverStore, and WatchRule adult-policy enforcement', () {
    test('RequestService validates coverUrl and ratchets isAdult from library, prior request, cover token, and instance', () async {
      final database = UniseerrDatabase.inMemory()
        ..setSetting('allowAdultContent', 'true');
      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          allowAdultContent: true,
        ),
        database: database,
      );
      addTearDown(app.close);

      final admin = database.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
        allowAdult: true,
      );
      final sfwUser = database.createUser(
        username: 'sfw',
        displayName: 'SFW',
        role: UserRole.user,
        allowAdult: false,
      );
      final adminKey =
          app.authService.createPersonalApiKey(user: admin, name: 'a')['key']
              as String;
      final sfwKey =
          app.authService.createPersonalApiKey(user: sfwUser, name: 's')['key']
              as String;

      // Invalid coverUrl values rejected with 400.
      for (final badCover in const <String>[
        'https://evil.example.com/tracker.png',
        '//evil.example.com/x.png',
        '/api/v1/covers/../../secret',
        '/api/v1/covers/token/abc?foo=bar',
      ]) {
        final badResp = await app.handler(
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
              'externalId': '10',
              'title': 'Bad Cover',
              'isAdult': false,
              'coverUrl': badCover,
            }),
          ),
        );
        expect(badResp.statusCode, 400, reason: 'Expected 400 for $badCover');
      }

      // 1. Library item isAdult=true blocks SFW user spoofing isAdult=false.
      database.upsertLibraryItem(
        id: const CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'retail',
          externalId: 'RJ100001',
        ),
        title: 'Adult Lib',
        isAdult: true,
      );
      final libRatchet = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8080/api/v1/requests'),
          headers: <String, String>{
            'x-api-key': sfwKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{
            'mediaType': 'manga',
            'providerId': 'retail',
            'externalId': 'RJ100001',
            'title': 'Spoofed',
            'isAdult': false,
          }),
        ),
      );
      expect(libRatchet.statusCode, 403);

      // 2. Prior adult request ratchets new request to adult.
      database.createMediaRequest(
        mediaId: const CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'retail',
          externalId: 'RJ100002',
        ),
        title: 'Adult Prior',
        isAdult: true,
      );
      final priorReqRatchet = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8080/api/v1/requests'),
          headers: <String, String>{
            'x-api-key': sfwKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{
            'mediaType': 'manga',
            'providerId': 'retail',
            'externalId': 'RJ100002',
            'title': 'Spoofed Prior',
            'isAdult': false,
          }),
        ),
      );
      expect(priorReqRatchet.statusCode, 403);

      // 3. Adult cover token ratchets request to adult (403 for SFW, stored isAdult=true for admin).
      final adultToken = await app.coverStore.storeCoverBytes(
        mediaId: const CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'retail',
          externalId: 'RJ100003',
        ),
        isAdult: true,
        bytes: validPngBytes,
      );
      final tokenRatchetSfw = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8080/api/v1/requests'),
          headers: <String, String>{
            'x-api-key': sfwKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{
            'mediaType': 'manga',
            'providerId': 'retail',
            'externalId': 'RJ100004',
            'title': 'Spoofed Token',
            'isAdult': false,
            'coverUrl': '/api/v1/covers/token/$adultToken',
          }),
        ),
      );
      expect(tokenRatchetSfw.statusCode, 403);

      final tokenRatchetAdmin = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8080/api/v1/requests'),
          headers: <String, String>{
            'x-api-key': adminKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{
            'mediaType': 'manga',
            'providerId': 'retail',
            'externalId': 'RJ100004',
            'title': 'Admin Token Ratchet',
            'isAdult': false,
            'coverUrl': '/api/v1/covers/token/$adultToken',
          }),
        ),
      );
      expect(tokenRatchetAdmin.statusCode, 201);
      expect(
        (jsonDecode(await tokenRatchetAdmin.readAsString())
            as Map<String, Object?>)['isAdult'],
        isTrue,
      );
    });

    test('CoverStore sends instance auth headers, re-checks instance.isAdult, ratchets index load, and enforces LRU cap', () async {
      final seenHeaders = <String, Map<String, String>>{};
      final mockInternal = MockClient((request) async {
        seenHeaders[request.url.host] = request.headers;
        return http.Response.bytes(validPngBytes, 200);
      });

      final database = UniseerrDatabase.inMemory()
        ..setSetting('allowAdultContent', 'true')
        ..createInstance(
          id: 'jf-1',
          kind: ServiceInstanceKind.jellyfin,
          name: 'Jellyfin',
          baseUrl: 'http://jellyfin:8096',
          apiKey: 'jf-secret-token',
          isAdult: false,
        )
        ..createInstance(
          id: 'komga-1',
          kind: ServiceInstanceKind.komga,
          name: 'Komga',
          baseUrl: 'http://komga:25600',
          apiKey: 'komga-secret-key',
          isAdult: false,
        );

      final integrationService = IntegrationService(
        database: database,
        httpClient: mockInternal,
      );
      final coverStore = CoverStore(
        configDir: tempDir.path,
        database: database,
        integrationService: integrationService,
        internalHttpClient: mockInternal,
        maxTokens: 3,
      );
      addTearDown(coverStore.close);

      final jfUrl = coverStore.registerCover(
        mediaId: const CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'jellyfin',
          externalId: 'm1',
        ),
        isAdult: false,
        instanceId: 'jf-1',
        remoteUrl: 'http://jellyfin:8096/Items/m1/Images/Primary',
      );
      final jfToken = jfUrl.split('/').last;
      await coverStore.fetchByToken(
        token: jfToken,
        serverAllowAdult: true,
        userAllowAdult: false,
      );
      expect(seenHeaders['jellyfin']?['x-emby-token'], 'jf-secret-token');

      final komgaUrl = coverStore.registerCover(
        mediaId: const CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'komga',
          externalId: 's1',
        ),
        isAdult: false,
        instanceId: 'komga-1',
        remoteUrl: 'http://komga:25600/api/v1/series/s1/thumbnail',
      );
      final komgaToken = komgaUrl.split('/').last;
      await coverStore.fetchByToken(
        token: komgaToken,
        serverAllowAdult: true,
        userAllowAdult: false,
      );
      expect(seenHeaders['komga']?['x-api-key'], 'komga-secret-key');

      // Flipping instance.isAdult=true blocks SFW fetch even for previously SFW token.
      database.updateInstance('jf-1', isAdult: true);
      await expectLater(
        () => coverStore.fetchByToken(
          token: jfToken,
          serverAllowAdult: true,
          userAllowAdult: false,
        ),
        throwsA(isA<ForbiddenError>()),
      );

      // LRU cap (maxTokens=3): order is [jfToken, komgaToken]. Registering
      // tmdb1 and tmdb2 evicts jfToken (oldest) while keeping komgaToken.
      coverStore.registerCover(
        mediaId: const CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '1',
        ),
        isAdult: false,
        remoteUrl: 'https://image.tmdb.org/t/p/w500/1.jpg',
      );
      coverStore.registerCover(
        mediaId: const CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '2',
        ),
        isAdult: false,
        remoteUrl: 'https://image.tmdb.org/t/p/w500/2.jpg',
      );
      await expectLater(
        () => coverStore.fetchByToken(
          token: jfToken,
          serverAllowAdult: true,
          userAllowAdult: true,
        ),
        throwsA(isA<NotFoundError>()),
      );
      final stillCached = await coverStore.fetchByToken(
        token: komgaToken,
        serverAllowAdult: true,
        userAllowAdult: true,
      );
      expect(stillCached.contentType, 'image/png');
      // Touching komgaToken moved it to MRU; adding 3 more evicts it.
      for (final id in const <String>['3', '4', '5']) {
        coverStore.registerCover(
          mediaId: CanonicalMediaId(
            mediaType: MediaType.movie,
            providerId: 'tmdb',
            externalId: id,
          ),
          isAdult: false,
          remoteUrl: 'https://image.tmdb.org/t/p/w500/$id.jpg',
        );
      }
      await expectLater(
        () => coverStore.fetchByToken(
          token: komgaToken,
          serverAllowAdult: true,
          userAllowAdult: true,
        ),
        throwsA(isA<NotFoundError>()),
      );

      // Reload index.json with adult entry followed by SFW entry for same canonicalKey -> stays adult.
      final reloadDir = Directory.systemTemp.createTempSync('uniseerr_idx_');
      addTearDown(() => reloadDir.deleteSync(recursive: true));
      final cacheDir = Directory(path.join(reloadDir.path, 'image_cache'))
        ..createSync(recursive: true);
      final adultTok = 'a' * 64;
      final sfwTok = 'b' * 64;
      File(path.join(cacheDir.path, 'index.json')).writeAsStringSync(
        jsonEncode(<String, Object?>{
          adultTok: <String, Object?>{
            'token': adultTok,
            'canonicalKey': 'manga:retail:RJ555555',
            'isAdult': true,
            'remoteUrl': 'https://$testCoverHost/adult.jpg',
          },
          sfwTok: <String, Object?>{
            'token': sfwTok,
            'canonicalKey': 'manga:retail:RJ555555',
            'isAdult': false,
            'remoteUrl': 'https://$testCoverHost/sfw.jpg',
          },
        }),
      );
      final reloadedStore = CoverStore(
        configDir: reloadDir.path,
        database: database,
        integrationService: integrationService,
      );
      addTearDown(reloadedStore.close);
      await expectLater(
        () => reloadedStore.fetchByCanonicalId(
          mediaId: const CanonicalMediaId(
            mediaType: MediaType.manga,
            providerId: 'retail',
            externalId: 'RJ555555',
          ),
          serverAllowAdult: true,
          userAllowAdult: false,
        ),
        throwsA(isA<ForbiddenError>()),
      );
    });

    test('WatchRuleService enforces owner allowAdult on update/run and filters matches by rule.providerId', () async {
      final mockTmdb = MockClient((request) async {
        return http.Response(
          jsonEncode(<String, Object?>{
            'results': <Map<String, Object?>>[
              <String, Object?>{
                'id': 1,
                'media_type': 'movie',
                'title': 'Match One',
                'adult': false,
              },
            ],
          }),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      });
      final database = UniseerrDatabase.inMemory()
        ..setSetting('allowAdultContent', 'true');
      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          allowAdultContent: true,
          anilistEnabled: false,
        ),
        database: database,
        tmdbClient: TmdbClient(apiKey: 'tmdb-key', httpClient: mockTmdb),
      );
      addTearDown(app.close);

      final admin = database.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
        allowAdult: true,
      );
      final user = database.createUser(
        username: 'member',
        displayName: 'Member',
        role: UserRole.user,
        allowAdult: false,
      );
      final rule = database.createWatchRule(
        userId: user.id,
        name: 'Member Adult Rule',
        mediaType: MediaType.manga,
        providerId: 'retail',
        query: 'test',
        isAdult: true,
        enabled: true,
      );

      // Admin with allowAdult=true cannot update or run an adult rule owned by SFW user.
      expect(
        () => app.watchRuleService.updateRule(
          actor: admin,
          serverAllowAdult: true,
          ruleId: rule.id,
          payload: <String, Object?>{'name': 'Renamed'},
        ),
        throwsA(isA<ForbiddenError>()),
      );
      await expectLater(
        () => app.watchRuleService.runRule(
          actor: admin,
          serverAllowAdult: true,
          ruleId: rule.id,
        ),
        throwsA(isA<ForbiddenError>()),
      );
      expect(database.getWatchRuleById(rule.id)!.autoPaused, isTrue);

      // SFW watch rule targeting 'anilist' never returns 'tmdb' results.
      final providerRule = database.createWatchRule(
        userId: admin.id,
        name: 'Provider Scoped',
        mediaType: MediaType.movie,
        providerId: 'anilist',
        query: 'match',
        isAdult: false,
      );
      final runResult = await app.watchRuleService.runRule(
        actor: admin,
        serverAllowAdult: true,
        ruleId: providerRule.id,
      );
      expect(runResult['matches'], isEmpty);
      expect(
        database.getWatchRuleById(providerRule.id)!.lastCheckedAt,
        isNotNull,
      );
    });
  });

  group('CoverStore local media ratchet enforcement', () {
    test('fetchByToken blocks SFW and ratchets once canonical media is adult in library, requests, or another cover entry', () async {
      final mockPublic = MockClient(
        (request) async => http.Response.bytes(validPngBytes, 200),
      );
      final database = UniseerrDatabase.inMemory()
        ..setSetting('allowAdultContent', 'true');
      final integrationService = IntegrationService(database: database);
      final coverStore = CoverStore(
        configDir: tempDir.path,
        database: database,
        integrationService: integrationService,
        publicHttpClient: mockPublic,
      );
      addTearDown(coverStore.close);

      // 1. Marked adult in library_items after SFW token registration.
      const libMediaId = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '901',
      );
      final libToken = coverStore
          .registerCover(
            mediaId: libMediaId,
            isAdult: false,
            remoteUrl: 'https://image.tmdb.org/t/p/w500/901.jpg',
          )
          .split('/')
          .last;
      database.upsertLibraryItem(
        id: libMediaId,
        title: 'Library Ratchet',
        isAdult: true,
      );
      await expectLater(
        () => coverStore.fetchByToken(
          token: libToken,
          serverAllowAdult: true,
          userAllowAdult: false,
        ),
        throwsA(isA<ForbiddenError>()),
      );
      expect(coverStore.isTokenAdult(libToken), isTrue);

      // 2. Marked adult in media_requests after SFW token registration.
      const reqMediaId = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '902',
      );
      final reqToken = coverStore
          .registerCover(
            mediaId: reqMediaId,
            isAdult: false,
            remoteUrl: 'https://image.tmdb.org/t/p/w500/902.jpg',
          )
          .split('/')
          .last;
      database.createMediaRequest(
        mediaId: reqMediaId,
        title: 'Request Ratchet',
        isAdult: true,
      );
      await expectLater(
        () => coverStore.fetchByToken(
          token: reqToken,
          serverAllowAdult: true,
          userAllowAdult: false,
        ),
        throwsA(isA<ForbiddenError>()),
      );
      expect(coverStore.isTokenAdult(reqToken), isTrue);

      // 3. Marked adult via another cover entry for the same canonical media.
      const siblingMediaId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'retail',
        externalId: 'RJ903',
      );
      final sfwSiblingToken = coverStore
          .registerCover(
            mediaId: siblingMediaId,
            isAdult: false,
            remoteUrl: 'https://$testCoverHost/sfw-903.jpg',
          )
          .split('/')
          .last;
      coverStore.registerCover(
        mediaId: siblingMediaId,
        isAdult: true,
        remoteUrl: 'https://$testCoverHost/adult-903.jpg',
      );
      await expectLater(
        () => coverStore.fetchByToken(
          token: sfwSiblingToken,
          serverAllowAdult: true,
          userAllowAdult: false,
        ),
        throwsA(isA<ForbiddenError>()),
      );
      expect(coverStore.isTokenAdult(sfwSiblingToken), isTrue);

      // 4. fetchByCanonicalId returns 403 when isMediaAdult(mediaId) is true via flipped instance.
      database.createInstance(
        id: 'komga-flip',
        kind: ServiceInstanceKind.komga,
        name: 'Komga Flip',
        baseUrl: 'http://komga-flip:25600',
        apiKey: 'secret',
        isAdult: false,
      );
      const flippedMediaId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'komga',
        externalId: 'series-904',
      );
      // Register an instance-backed token first, then an unrelated SFW CDN token.
      coverStore.registerCover(
        mediaId: flippedMediaId,
        isAdult: false,
        instanceId: 'komga-flip',
        remoteUrl: 'http://komga-flip:25600/api/v1/series/series-904/thumbnail',
      );
      coverStore.registerCover(
        mediaId: flippedMediaId,
        isAdult: false,
        remoteUrl: 'https://$testCoverHost/cdn-904.jpg',
      );
      database.updateInstance('komga-flip', isAdult: true);
      expect(coverStore.isMediaAdult(flippedMediaId), isTrue);
      await expectLater(
        () => coverStore.fetchByCanonicalId(
          mediaId: flippedMediaId,
          serverAllowAdult: true,
          userAllowAdult: false,
        ),
        throwsA(isA<ForbiddenError>()),
      );
    });
  });

  group('CoverStore canonical ratchet & instance flip regressions (R4-L2)', () {
    test('isTokenAdult checks canonical media, fetchByCanonicalId persists ratchet on 403, and PATCH instance isAdult ratchets tokens', () async {
      final database = UniseerrDatabase.inMemory()
        ..setSetting('allowAdultContent', 'true');
      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          allowAdultContent: true,
        ),
        database: database,
      );
      addTearDown(app.close);

      final admin = database.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
        allowAdult: true,
      );
      final adminKey =
          app.authService.createPersonalApiKey(user: admin, name: 'a')['key']
              as String;

      // 1. isTokenAdult returns true for a SFW token whose canonical media is later marked adult.
      const mediaId = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '950',
      );
      final sfwToken = app.coverStore
          .registerCover(
            mediaId: mediaId,
            isAdult: false,
            remoteUrl: 'https://image.tmdb.org/t/p/w500/950.jpg',
          )
          .split('/')
          .last;
      expect(app.coverStore.isTokenAdult(sfwToken), isFalse);
      database.upsertLibraryItem(
        id: mediaId,
        title: 'Ratcheted Later',
        isAdult: true,
      );
      expect(app.coverStore.isTokenAdult(sfwToken), isTrue);

      // 2. fetchByCanonicalId persists ratchet on 403 even if the adult instance is later deleted.
      database.createInstance(
        id: 'komga-temp',
        kind: ServiceInstanceKind.komga,
        name: 'Komga Temp',
        baseUrl: 'http://komga-temp:25600',
        apiKey: 'secret',
        isAdult: false,
      );
      const persistMediaId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'komga',
        externalId: 'series-951',
      );
      final instanceToken = app.coverStore
          .registerCover(
            mediaId: persistMediaId,
            isAdult: false,
            instanceId: 'komga-temp',
            remoteUrl:
                'http://komga-temp:25600/api/v1/series/series-951/thumbnail',
          )
          .split('/')
          .last;
      final cdnToken = app.coverStore
          .registerCover(
            mediaId: persistMediaId,
            isAdult: false,
            remoteUrl: 'https://$testCoverHost/cdn-951.jpg',
          )
          .split('/')
          .last;
      database.updateInstance('komga-temp', isAdult: true);
      await expectLater(
        () => app.coverStore.fetchByCanonicalId(
          mediaId: persistMediaId,
          serverAllowAdult: true,
          userAllowAdult: false,
        ),
        throwsA(isA<ForbiddenError>()),
      );
      database.deleteInstance('komga-temp');
      expect(app.coverStore.isTokenAdult(instanceToken), isTrue);
      expect(app.coverStore.isTokenAdult(cdnToken), isTrue);
      expect(app.coverStore.isCanonicalMediaAdult(persistMediaId), isTrue);

      // 3. PATCH /api/v1/instances/{id} transitioning isAdult false -> true ratchets tokens.
      database.createInstance(
        id: 'komga-patch',
        kind: ServiceInstanceKind.komga,
        name: 'Komga Patch',
        baseUrl: 'http://komga-patch:25600',
        apiKey: 'secret',
        isAdult: false,
      );
      const patchMediaId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'komga',
        externalId: 'series-952',
      );
      final patchedToken = app.coverStore
          .registerCover(
            mediaId: patchMediaId,
            isAdult: false,
            instanceId: 'komga-patch',
            remoteUrl:
                'http://komga-patch:25600/api/v1/series/series-952/thumbnail',
          )
          .split('/')
          .last;
      expect(app.coverStore.isTokenAdult(patchedToken), isFalse);

      final patchResp = await app.handler(
        shelf.Request(
          'PATCH',
          Uri.parse('http://localhost:8080/api/v1/instances/komga-patch'),
          headers: <String, String>{
            'x-api-key': adminKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{'isAdult': true}),
        ),
      );
      expect(patchResp.statusCode, 200);
      database.deleteInstance('komga-patch');
      expect(app.coverStore.isTokenAdult(patchedToken), isTrue);
    });
  });

  group('CoverStore concurrent post-download ratchet enforcement', () {
    test('fetchByToken re-checks adult status after download and preserves adult flag monotonically', () async {
      final downloadStarted = Completer<void>();
      final releaseDownload = Completer<void>();
      final mockPublic = MockClient((request) async {
        if (!downloadStarted.isCompleted) {
          downloadStarted.complete();
        }
        await releaseDownload.future;
        return http.Response.bytes(validPngBytes, 200);
      });
      final database = UniseerrDatabase.inMemory()
        ..setSetting('allowAdultContent', 'true');
      final integrationService = IntegrationService(database: database);
      final coverStore = CoverStore(
        configDir: tempDir.path,
        database: database,
        integrationService: integrationService,
        publicHttpClient: mockPublic,
      );
      addTearDown(coverStore.close);

      const mediaId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'retail',
        externalId: 'RJ995001',
      );
      final token = coverStore
          .registerCover(
            mediaId: mediaId,
            isAdult: false,
            remoteUrl: 'https://$testCoverHost/rj995001.jpg',
          )
          .split('/')
          .last;
      expect(coverStore.isTokenAdult(token), isFalse);

      final fetchFuture = coverStore.fetchByToken(
        token: token,
        serverAllowAdult: true,
        userAllowAdult: false,
      );

      // Wait until the upstream fetch is in flight, then ratchet the media/token adult.
      await downloadStarted.future;
      database.upsertLibraryItem(
        id: mediaId,
        title: 'Concurrently Ratcheted',
        isAdult: true,
      );
      coverStore.ratchetCanonicalMediaAdult(mediaId);
      expect(coverStore.isTokenAdult(token), isTrue);

      releaseDownload.complete();

      await expectLater(
        fetchFuture,
        throwsA(
          isA<ForbiddenError>().having(
            (error) => error.code,
            'code',
            'adult_policy_denied',
          ),
        ),
      );
      expect(coverStore.isTokenAdult(token), isTrue);

      // Re-storing SFW bytes for an already-adult inline token must not downgrade it.
      const inlineMediaId = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '995002',
      );
      final inlineToken = await coverStore.storeCoverBytes(
        mediaId: inlineMediaId,
        isAdult: true,
        bytes: validPngBytes,
      );
      expect(coverStore.isTokenAdult(inlineToken), isTrue);
      await coverStore.storeCoverBytes(
        mediaId: inlineMediaId,
        isAdult: false,
        bytes: validPngBytes,
      );
      expect(coverStore.isTokenAdult(inlineToken), isTrue);
    });
  });
}
