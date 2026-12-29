import 'dart:convert';
import 'dart:io';

import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr/src/services/blocklist_service.dart';
import 'package:uniseerr/src/services/override_rule_service.dart';
import 'package:uniseerr/uniseerr.dart';

import 'test_support.dart';

Future<shelf.Response> _sendJson(
  UniseerrApp app,
  String method,
  String path, {
  String? cookie,
  Object? body,
}) async {
  return await app.handler(
    shelf.Request(
      method,
      Uri.parse('http://localhost:8080$path'),
      headers: <String, String>{
        'cookie': ?cookie,
        if (body != null) 'content-type': 'application/json',
        if (method != 'GET' && method != 'HEAD')
          'origin': 'http://localhost:8080',
      },
      body: body != null ? jsonEncode(body) : null,
    ),
  );
}

Future<String> _login(
  UniseerrApp app, {
  required String username,
  required String password,
}) async {
  final response = await _sendJson(
    app,
    'POST',
    '/api/v1/auth/login',
    body: <String, Object?>{'username': username, 'password': password},
  );
  expect(response.statusCode, 200, reason: await response.readAsString());
  return 'uniseerr_session=${extractCookieValue(response.headers['set-cookie']!, 'uniseerr_session')}';
}

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = createPackageTestTempDir('uniseerr_override_blocklist_test_');
  });

  group('Override rules', () {
    test('supports admin CRUD, validation, priority ordering, and condition matching', () async {
      final fixedNow = DateTime.utc(2026, 12, 29, 12, 0);
      final database = UniseerrDatabase.inMemory();
      final hasher = FakePasswordHasher();
      final app = UniseerrApp.create(
        config: UniseerrConfig(configDir: tempDir.path),
        database: database,
        passwordHasher: hasher,
        clock: () => fixedNow,
      );
      addTearDown(app.close);

      final passwordHash = await hasher.hash('Password123!');
      database.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
        passwordHash: passwordHash,
        allowAdult: false,
        now: fixedNow,
      );
      final alice = database.createUser(
        username: 'alice',
        displayName: 'Alice',
        passwordHash: passwordHash,
        allowAdult: false,
        now: fixedNow,
      );
      database.createInstance(
        id: 'radarr-main',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr Main',
        baseUrl: 'http://radarr:7878',
        mediaTypes: const <MediaType>[MediaType.movie],
        isAdult: false,
        enabled: true,
        now: fixedNow,
      );
      database.createInstance(
        id: 'radarr-4k',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr 4K',
        baseUrl: 'http://radarr-4k:7878',
        mediaTypes: const <MediaType>[MediaType.movie],
        isAdult: false,
        enabled: true,
        now: fixedNow,
      );
      database.createInstance(
        id: 'radarr-disabled',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr Disabled',
        baseUrl: 'http://radarr-old:7878',
        mediaTypes: const <MediaType>[MediaType.movie],
        isAdult: false,
        enabled: false,
        now: fixedNow,
      );

      final adminCookie = await _login(
        app,
        username: 'admin',
        password: 'Password123!',
      );
      final aliceCookie = await _login(
        app,
        username: 'alice',
        password: 'Password123!',
      );

      // Unauthenticated and non-admin rejected
      expect(
        (await _sendJson(app, 'GET', '/api/v1/override-rules')).statusCode,
        401,
      );
      expect(
        (await _sendJson(
          app,
          'GET',
          '/api/v1/override-rules',
          cookie: aliceCookie,
        )).statusCode,
        403,
      );

      // Validation errors
      final missingName = await _sendJson(
        app,
        'POST',
        '/api/v1/override-rules',
        cookie: adminCookie,
        body: <String, Object?>{'name': '   ', 'priority': 10},
      );
      expect(missingName.statusCode, 400);

      final badPriority = await _sendJson(
        app,
        'POST',
        '/api/v1/override-rules',
        cookie: adminCookie,
        body: <String, Object?>{'name': 'Bad Priority', 'priority': '10'},
      );
      expect(badPriority.statusCode, 400);

      final badMediaType = await _sendJson(
        app,
        'POST',
        '/api/v1/override-rules',
        cookie: adminCookie,
        body: <String, Object?>{
          'name': 'Bad Media',
          'priority': 10,
          'conditions': <String, Object?>{
            'mediaTypes': <String>['podcast'],
          },
        },
      );
      expect(badMediaType.statusCode, 400);

      final missingInstance = await _sendJson(
        app,
        'POST',
        '/api/v1/override-rules',
        cookie: adminCookie,
        body: <String, Object?>{
          'name': 'Missing Target',
          'priority': 10,
          'actions': <String, Object?>{'targetInstanceId': 'does-not-exist'},
        },
      );
      expect(missingInstance.statusCode, 400);

      final disabledInstance = await _sendJson(
        app,
        'POST',
        '/api/v1/override-rules',
        cookie: adminCookie,
        body: <String, Object?>{
          'name': 'Disabled Target',
          'priority': 10,
          'actions': <String, Object?>{'targetInstanceId': 'radarr-disabled'},
        },
      );
      expect(disabledInstance.statusCode, 400);

      // Create lower-priority fallback rule (priority 50)
      final fallbackRes = await _sendJson(
        app,
        'POST',
        '/api/v1/override-rules',
        cookie: adminCookie,
        body: <String, Object?>{
          'name': 'Default Movies',
          'priority': 50,
          'enabled': true,
          'conditions': <String, Object?>{
            'mediaTypes': <String>['MOVIE'],
          },
          'actions': <String, Object?>{
            'targetInstanceId': 'radarr-main',
            'qualityProfileId': '4',
            'rootFolderPath': '/movies',
            'tags': <String>['default'],
            'translate': false,
          },
        },
      );
      final fallbackBody = await fallbackRes.readAsString();
      expect(fallbackRes.statusCode, 201, reason: fallbackBody);
      final fallbackRule = jsonDecode(fallbackBody) as Map<String, Object?>;
      final fallbackId = fallbackRule['id'] as String;

      // Create higher-priority specific rule (priority 10)
      final specificRes = await _sendJson(
        app,
        'POST',
        '/api/v1/override-rules',
        cookie: adminCookie,
        body: <String, Object?>{
          'name': 'Alice JP Sci-Fi 4K',
          'priority': 10,
          'enabled': true,
          'conditions': <String, Object?>{
            'mediaTypes': <String>['movie'],
            'providerIds': <String>['TMDB'],
            'genres': <String>['Sci-Fi'],
            'languages': <String>['JA'],
            'userIds': <int>[alice.id],
            'isAdult': false,
            'is4k': true,
          },
          'actions': <String, Object?>{
            'targetInstanceId': 'radarr-4k',
            'qualityProfileId': '7',
            'rootFolderPath': '/movies-4k',
            'tags': <String>['4k', 'jp'],
            'translate': true,
          },
        },
      );
      final specificBody = await specificRes.readAsString();
      expect(specificRes.statusCode, 201, reason: specificBody);
      final specificRule = jsonDecode(specificBody) as Map<String, Object?>;
      final specificId = specificRule['id'] as String;

      // List returns rules sorted by ascending priority
      final listRes = await _sendJson(
        app,
        'GET',
        '/api/v1/override-rules',
        cookie: adminCookie,
      );
      expect(listRes.statusCode, 200);
      final items =
          ((jsonDecode(await listRes.readAsString()) as Map)['items'] as List)
              .cast<Map<String, Object?>>();
      expect(items.map((item) => item['id']).toList(), <String>[
        specificId,
        fallbackId,
      ]);

      // evaluateFirstMatch picks priority 10 rule with case-insensitive matching
      final OverrideRuleService service = app.overrideRuleService;
      final matchedSpecific = service.evaluateFirstMatch(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        genres: const <String>['Drama', 'sci-fi'],
        languages: const <String>['ja'],
        userId: alice.id,
        isAdult: false,
        is4k: true,
        allowAdult: false,
      );
      expect(matchedSpecific, isNotNull);
      expect(matchedSpecific!.targetInstanceId, 'radarr-4k');
      expect(matchedSpecific.qualityProfileId, '7');
      expect(matchedSpecific.rootFolderPath, '/movies-4k');
      expect(matchedSpecific.tags, <String>['4k', 'jp']);
      expect(matchedSpecific.translate, isTrue);

      // Non-4K request skips priority 10 and matches priority 50
      final matchedFallback = service.evaluateFirstMatch(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        genres: const <String>['sci-fi'],
        languages: const <String>['ja'],
        userId: alice.id,
        isAdult: false,
        is4k: false,
        allowAdult: false,
      );
      expect(matchedFallback, isNotNull);
      expect(matchedFallback!.targetInstanceId, 'radarr-main');

      // Non-matching mediaType returns null
      expect(
        service.evaluateFirstMatch(
          mediaType: MediaType.audio,
          providerId: 'tmdb',
          userId: alice.id,
          isAdult: false,
          is4k: false,
          allowAdult: false,
        ),
        isNull,
      );

      // PATCH disables priority 10 rule -> falls through to priority 50
      final patchRes = await _sendJson(
        app,
        'PATCH',
        '/api/v1/override-rules/$specificId',
        cookie: adminCookie,
        body: <String, Object?>{'enabled': false},
      );
      expect(patchRes.statusCode, 200, reason: await patchRes.readAsString());
      final afterDisable = service.evaluateFirstMatch(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        genres: const <String>['sci-fi'],
        languages: const <String>['ja'],
        userId: alice.id,
        isAdult: false,
        is4k: true,
        allowAdult: false,
      );
      expect(afterDisable!.targetInstanceId, 'radarr-main');

      // DELETE removes rule
      final deleteRes = await _sendJson(
        app,
        'DELETE',
        '/api/v1/override-rules/$specificId',
        cookie: adminCookie,
      );
      expect(deleteRes.statusCode, 204);
      final missingDelete = await _sendJson(
        app,
        'DELETE',
        '/api/v1/override-rules/$specificId',
        cookie: adminCookie,
      );
      expect(missingDelete.statusCode, 404);
    });

    test('enforces AdultPolicy guard on admin mutation and evaluateFirstMatch', () async {
      final fixedNow = DateTime.utc(2026, 12, 29, 12, 0);
      final database = UniseerrDatabase.inMemory();
      final hasher = FakePasswordHasher();
      database.setSetting('allowAdultContent', 'true');

      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          allowAdultContent: true,
        ),
        database: database,
        passwordHasher: hasher,
        clock: () => fixedNow,
      );
      addTearDown(app.close);

      final passwordHash = await hasher.hash('Password123!');
      database.createInitialAdmin(
        username: 'adult_admin',
        displayName: 'Adult Admin',
        passwordHash: passwordHash,
        allowAdult: true,
        now: fixedNow,
      );
      database.createUser(
        username: 'sfw_admin',
        displayName: 'SFW Admin',
        role: UserRole.admin,
        passwordHash: passwordHash,
        allowAdult: false,
        now: fixedNow,
      );
      final viewer = database.createUser(
        username: 'viewer',
        displayName: 'Viewer',
        passwordHash: passwordHash,
        allowAdult: false,
        now: fixedNow,
      );
      database.createInstance(
        id: 'inkarr-adult',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr Adult',
        baseUrl: 'http://inkarr-adult:8080',
        mediaTypes: const <MediaType>[MediaType.manga],
        isAdult: true,
        enabled: true,
        now: fixedNow,
      );
      database.createInstance(
        id: 'inkarr-sfw',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr SFW',
        baseUrl: 'http://inkarr-sfw:8080',
        mediaTypes: const <MediaType>[MediaType.manga],
        isAdult: false,
        enabled: true,
        now: fixedNow,
      );

      final adultAdminCookie = await _login(
        app,
        username: 'adult_admin',
        password: 'Password123!',
      );
      final sfwAdminCookie = await _login(
        app,
        username: 'sfw_admin',
        password: 'Password123!',
      );

      // SFW admin cannot create a rule targeting an isAdult instance
      final deniedCreate = await _sendJson(
        app,
        'POST',
        '/api/v1/override-rules',
        cookie: sfwAdminCookie,
        body: <String, Object?>{
          'name': 'Sneaky Adult Route',
          'priority': 1,
          'actions': <String, Object?>{'targetInstanceId': 'inkarr-adult'},
        },
      );
      expect(deniedCreate.statusCode, 403);
      expect(
        ((jsonDecode(await deniedCreate.readAsString()) as Map)['error']
            as Map)['code'],
        'adult_policy_denied',
      );

      // Adult admin creates a high-priority rule targeting isAdult instance
      // with NO isAdult condition (worst-case misconfiguration!)
      final adultRuleRes = await _sendJson(
        app,
        'POST',
        '/api/v1/override-rules',
        cookie: adultAdminCookie,
        body: <String, Object?>{
          'name': 'Priority Adult Route',
          'priority': 1,
          'conditions': <String, Object?>{
            'mediaTypes': <String>['manga'],
          },
          'actions': <String, Object?>{
            'targetInstanceId': 'inkarr-adult',
            'tags': <String>['adult'],
          },
        },
      );
      expect(adultRuleRes.statusCode, 201);
      final adultRuleId =
          (jsonDecode(await adultRuleRes.readAsString()) as Map)['id']
              as String;

      // SFW fallback rule at priority 50
      final sfwRuleRes = await _sendJson(
        app,
        'POST',
        '/api/v1/override-rules',
        cookie: sfwAdminCookie,
        body: <String, Object?>{
          'name': 'Safe Manga Route',
          'priority': 50,
          'conditions': <String, Object?>{
            'mediaTypes': <String>['manga'],
          },
          'actions': <String, Object?>{'targetInstanceId': 'inkarr-sfw'},
        },
      );
      expect(sfwRuleRes.statusCode, 201);

      // SFW admin cannot PATCH existing rule to target an adult instance either
      final sfwRuleId =
          (jsonDecode(await sfwRuleRes.readAsString()) as Map)['id'] as String;
      final deniedPatch = await _sendJson(
        app,
        'PATCH',
        '/api/v1/override-rules/$sfwRuleId',
        cookie: sfwAdminCookie,
        body: <String, Object?>{
          'actions': <String, Object?>{'targetInstanceId': 'inkarr-adult'},
        },
      );
      expect(deniedPatch.statusCode, 403);

      // evaluateFirstMatch MUST skip the priority-1 adult target rule when allowAdult == false
      final forSfwUser = app.overrideRuleService.evaluateFirstMatch(
        mediaType: MediaType.manga,
        providerId: 'anilist',
        userId: viewer.id,
        isAdult: false,
        is4k: false,
        allowAdult: false,
      );
      expect(forSfwUser, isNotNull);
      expect(forSfwUser!.targetInstanceId, 'inkarr-sfw');

      // evaluateFirstMatch picks priority-1 rule when allowAdult == true
      final forAdultUser = app.overrideRuleService.evaluateFirstMatch(
        mediaType: MediaType.manga,
        providerId: 'anilist',
        userId: viewer.id,
        isAdult: true,
        is4k: false,
        allowAdult: true,
      );
      expect(forAdultUser, isNotNull);
      expect(forAdultUser!.targetInstanceId, 'inkarr-adult');

      // SFW admin cannot delete/modify the adult rule directly
      expect(
        (await _sendJson(
          app,
          'DELETE',
          '/api/v1/override-rules/$adultRuleId',
          cookie: sfwAdminCookie,
        )).statusCode,
        403,
      );

      // SFW admin cannot create a rule with conditions.isAdult == true (even without adult targetInstanceId)
      final deniedAdultCondCreate = await _sendJson(
        app,
        'POST',
        '/api/v1/override-rules',
        cookie: sfwAdminCookie,
        body: <String, Object?>{
          'name': 'Adult Condition Rule',
          'priority': 20,
          'conditions': <String, Object?>{'isAdult': true},
        },
      );
      expect(deniedAdultCondCreate.statusCode, 403);
      expect(
        ((jsonDecode(await deniedAdultCondCreate.readAsString())
                as Map)['error']
            as Map)['code'],
        'adult_policy_denied',
      );

      // SFW admin cannot PATCH an SFW rule to set conditions.isAdult == true
      final deniedAdultCondPatch = await _sendJson(
        app,
        'PATCH',
        '/api/v1/override-rules/$sfwRuleId',
        cookie: sfwAdminCookie,
        body: <String, Object?>{
          'conditions': <String, Object?>{'isAdult': true},
        },
      );
      expect(deniedAdultCondPatch.statusCode, 403);

      // Adult admin creates a rule with conditions.isAdult == true and no target instance
      final adultCondRes = await _sendJson(
        app,
        'POST',
        '/api/v1/override-rules',
        cookie: adultAdminCookie,
        body: <String, Object?>{
          'name': 'Tag Adult Only',
          'priority': 30,
          'conditions': <String, Object?>{'isAdult': true},
          'actions': <String, Object?>{
            'tags': <String>['adult-tag'],
          },
        },
      );
      expect(adultCondRes.statusCode, 201);
      final adultCondRuleId =
          (jsonDecode(await adultCondRes.readAsString()) as Map)['id']
              as String;

      // SFW admin GET /api/v1/override-rules hides both adult-target and adult-condition rules
      final sfwListRes = await _sendJson(
        app,
        'GET',
        '/api/v1/override-rules',
        cookie: sfwAdminCookie,
      );
      expect(sfwListRes.statusCode, 200);
      final sfwListedIds =
          ((jsonDecode(await sfwListRes.readAsString()) as Map)['items']
                  as List)
              .cast<Map<String, Object?>>()
              .map((item) => item['id'] as String)
              .toList();
      expect(sfwListedIds, <String>[sfwRuleId]);

      // Adult admin sees all three rules
      final adultListRes = await _sendJson(
        app,
        'GET',
        '/api/v1/override-rules',
        cookie: adultAdminCookie,
      );
      expect(adultListRes.statusCode, 200);
      final adultListedIds =
          ((jsonDecode(await adultListRes.readAsString()) as Map)['items']
                  as List)
              .cast<Map<String, Object?>>()
              .map((item) => item['id'] as String)
              .toList();
      expect(
        adultListedIds,
        containsAll(<String>[adultRuleId, adultCondRuleId, sfwRuleId]),
      );

      // SFW admin cannot PATCH or DELETE an existing conditions.isAdult == true rule
      expect(
        (await _sendJson(
          app,
          'PATCH',
          '/api/v1/override-rules/$adultCondRuleId',
          cookie: sfwAdminCookie,
          body: <String, Object?>{'enabled': false},
        )).statusCode,
        403,
      );
      expect(
        (await _sendJson(
          app,
          'DELETE',
          '/api/v1/override-rules/$adultCondRuleId',
          cookie: sfwAdminCookie,
        )).statusCode,
        403,
      );
    });
  });

  group('Title blocklist', () {
    test('supports CRUD, search, RBAC, AdultPolicy hiding/ratcheting, and isBlocklisted', () async {
      final fixedNow = DateTime.utc(2026, 12, 29, 12, 0);
      final database = UniseerrDatabase.inMemory();
      final hasher = FakePasswordHasher();
      database.setSetting('allowAdultContent', 'true');

      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          allowAdultContent: true,
        ),
        database: database,
        passwordHasher: hasher,
        clock: () => fixedNow,
      );
      addTearDown(app.close);

      final passwordHash = await hasher.hash('Password123!');
      database.createInitialAdmin(
        username: 'adult_admin',
        displayName: 'Adult Admin',
        passwordHash: passwordHash,
        allowAdult: true,
        now: fixedNow,
      );
      database.createUser(
        username: 'sfw_admin',
        displayName: 'SFW Admin',
        role: UserRole.admin,
        passwordHash: passwordHash,
        allowAdult: false,
        now: fixedNow,
      );
      database.createUser(
        username: 'alice',
        displayName: 'Alice',
        passwordHash: passwordHash,
        allowAdult: false,
        now: fixedNow,
      );

      final adultAdminCookie = await _login(
        app,
        username: 'adult_admin',
        password: 'Password123!',
      );
      final sfwAdminCookie = await _login(
        app,
        username: 'sfw_admin',
        password: 'Password123!',
      );
      final aliceCookie = await _login(
        app,
        username: 'alice',
        password: 'Password123!',
      );

      // Unauthenticated rejected
      expect(
        (await _sendJson(app, 'GET', '/api/v1/blocklist')).statusCode,
        401,
      );

      // Non-admin cannot add or remove
      expect(
        (await _sendJson(
          app,
          'POST',
          '/api/v1/blocklist',
          cookie: aliceCookie,
          body: <String, Object?>{
            'mediaType': 'movie',
            'providerId': 'tmdb',
            'externalId': '101',
            'title': 'Blocked Movie',
            'isAdult': false,
          },
        )).statusCode,
        403,
      );

      // Missing explicit boolean isAdult rejected
      final missingAdult = await _sendJson(
        app,
        'POST',
        '/api/v1/blocklist',
        cookie: adultAdminCookie,
        body: <String, Object?>{
          'mediaType': 'movie',
          'providerId': 'tmdb',
          'externalId': '101',
          'title': 'Blocked Movie',
        },
      );
      expect(missingAdult.statusCode, 400);

      // Admin adds SFW item
      final sfwAdd = await _sendJson(
        app,
        'POST',
        '/api/v1/blocklist',
        cookie: adultAdminCookie,
        body: <String, Object?>{
          'mediaType': 'movie',
          'providerId': 'TMDB',
          'externalId': '101',
          'title': 'Blocked SFW Movie',
          'isAdult': false,
          'reason': 'Low quality release',
        },
      );
      final sfwAddBody = await sfwAdd.readAsString();
      expect(sfwAdd.statusCode, 201, reason: sfwAddBody);
      final sfwAdded = jsonDecode(sfwAddBody) as Map<String, Object?>;
      expect(sfwAdded['providerId'], 'tmdb');
      expect(sfwAdded['reason'], 'Low quality release');
      expect(sfwAdded['blockedByUsername'], 'adult_admin');

      // Admin adds adult item
      final adultAdd = await _sendJson(
        app,
        'POST',
        '/api/v1/blocklist',
        cookie: adultAdminCookie,
        body: <String, Object?>{
          'mediaType': 'manga',
          'providerId': 'anilist',
          'externalId': '555',
          'title': 'Secret Adult Manga',
          'isAdult': true,
          'reason': 'Admin policy',
        },
      );
      expect(adultAdd.statusCode, 201);

      // SFW admin cannot add an item whose local library record is adult
      database.upsertLibraryItem(
        id: CanonicalMediaId(
          mediaType: MediaType.anime,
          providerId: 'anilist',
          externalId: '888',
        ),
        title: 'Locally Adult Anime',
        isAdult: true,
      );
      final ratchetDenied = await _sendJson(
        app,
        'POST',
        '/api/v1/blocklist',
        cookie: sfwAdminCookie,
        body: <String, Object?>{
          'mediaType': 'anime',
          'providerId': 'anilist',
          'externalId': '888',
          'title': 'Locally Adult Anime',
          'isAdult': false,
        },
      );
      expect(ratchetDenied.statusCode, 403);
      expect(
        ((jsonDecode(await ratchetDenied.readAsString()) as Map)['error']
            as Map)['code'],
        'adult_policy_denied',
      );

      // BlocklistService.isBlocklisted reflects exact CanonicalMediaId
      final BlocklistService service = app.blocklistService;
      expect(
        service.isBlocklisted(
          CanonicalMediaId(
            mediaType: MediaType.movie,
            providerId: 'tmdb',
            externalId: '101',
          ),
        ),
        isTrue,
      );
      expect(
        service.isBlocklisted(
          CanonicalMediaId(
            mediaType: MediaType.manga,
            providerId: 'anilist',
            externalId: '555',
          ),
        ),
        isTrue,
      );
      expect(
        service.isBlocklisted(
          CanonicalMediaId(
            mediaType: MediaType.movie,
            providerId: 'tmdb',
            externalId: '999',
          ),
        ),
        isFalse,
      );

      // Authenticated SFW user sees only SFW entry
      final aliceList = await _sendJson(
        app,
        'GET',
        '/api/v1/blocklist',
        cookie: aliceCookie,
      );
      expect(aliceList.statusCode, 200);
      final aliceItems =
          ((jsonDecode(await aliceList.readAsString()) as Map)['items'] as List)
              .cast<Map<String, Object?>>();
      expect(aliceItems.map((item) => item['externalId']), <String>['101']);

      // Adult admin sees both entries and can filter with ?q=
      final adultList = await _sendJson(
        app,
        'GET',
        '/api/v1/blocklist',
        cookie: adultAdminCookie,
      );
      expect(
        ((jsonDecode(await adultList.readAsString()) as Map)['items'] as List)
            .length,
        2,
      );
      final filteredList = await _sendJson(
        app,
        'GET',
        '/api/v1/blocklist?q=secret',
        cookie: adultAdminCookie,
      );
      final filteredItems =
          ((jsonDecode(await filteredList.readAsString()) as Map)['items']
                  as List)
              .cast<Map<String, Object?>>();
      expect(filteredItems.map((item) => item['externalId']), <String>['555']);

      // SFW admin gets 403 trying to delete hidden adult entry
      final deniedDelete = await _sendJson(
        app,
        'DELETE',
        '/api/v1/blocklist/manga/anilist/555',
        cookie: sfwAdminCookie,
      );
      expect(deniedDelete.statusCode, 403);
      expect(
        ((jsonDecode(await deniedDelete.readAsString()) as Map)['error']
            as Map)['code'],
        'adult_policy_denied',
      );

      // Adult admin removes SFW item -> 204, then 404
      expect(
        (await _sendJson(
          app,
          'DELETE',
          '/api/v1/blocklist/movie/tmdb/101',
          cookie: adultAdminCookie,
        )).statusCode,
        204,
      );
      expect(
        (await _sendJson(
          app,
          'DELETE',
          '/api/v1/blocklist/movie/tmdb/101',
          cookie: adultAdminCookie,
        )).statusCode,
        404,
      );
      expect(
        service.isBlocklisted(
          CanonicalMediaId(
            mediaType: MediaType.movie,
            providerId: 'tmdb',
            externalId: '101',
          ),
        ),
        isFalse,
      );
    });
  });
}
