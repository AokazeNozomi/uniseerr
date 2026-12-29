import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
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

MockClient _fakeRadarrClient({
  required List<Map<String, Object?>> capturedAdds,
  required List<String> capturedHosts,
}) {
  final tagsByHost = <String, Map<String, int>>{};
  var nextTagId = 100;
  var nextMovieId = 500;
  return MockClient((request) async {
    final host = request.url.host;
    if (request.method == 'POST' && request.url.path == '/api/v3/movie') {
      capturedHosts.add(host);
      final body = jsonDecode(request.body) as Map<String, Object?>;
      capturedAdds.add(<String, Object?>{'_host': host, ...body});
      final id = nextMovieId++;
      return http.Response(
        jsonEncode(<String, Object?>{'id': id, 'title': body['title']}),
        201,
      );
    }
    if (request.method == 'GET' && request.url.path == '/api/v3/tag') {
      final hostTags = tagsByHost.putIfAbsent(host, () => <String, int>{});
      return http.Response(
        jsonEncode(<Map<String, Object?>>[
          for (final entry in hostTags.entries)
            <String, Object?>{'id': entry.value, 'label': entry.key},
        ]),
        200,
      );
    }
    if (request.method == 'POST' && request.url.path == '/api/v3/tag') {
      final body = jsonDecode(request.body) as Map<String, Object?>;
      final label = (body['label'] as String).toLowerCase();
      final hostTags = tagsByHost.putIfAbsent(host, () => <String, int>{});
      final id = hostTags.putIfAbsent(label, () => nextTagId++);
      return http.Response(
        jsonEncode(<String, Object?>{'id': id, 'label': label}),
        201,
      );
    }
    if (request.method == 'GET' && request.url.path == '/api/v3/rootfolder') {
      return http.Response(
        jsonEncode(<Map<String, Object?>>[
          <String, Object?>{'id': 1, 'path': '/default-movies'},
        ]),
        200,
      );
    }
    if (request.method == 'GET' &&
        request.url.path == '/api/v3/qualityprofile') {
      return http.Response(
        jsonEncode(<Map<String, Object?>>[
          <String, Object?>{'id': 1, 'name': 'Default'},
        ]),
        200,
      );
    }
    return http.Response('{}', 404);
  });
}

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = createPackageTestTempDir('uniseerr_seerr_parity_wiring_');
  });

  test('createRequest enforces blocklist after AdultPolicy so unauthorized adult requests return adult_policy_denied first', () async {
    final fixedNow = DateTime.utc(2026, 12, 29, 12, 0);
    final database = UniseerrDatabase.inMemory()
      ..settings.set('allowAdultContent', 'true');
    final hasher = FakePasswordHasher();
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, allowAdultContent: true),
      database: database,
      passwordHasher: hasher,
      clock: () => fixedNow,
    );
    addTearDown(app.close);

    final passwordHash = await hasher.hash('Password123!');
    database.users.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
      passwordHash: passwordHash,
      allowAdult: true,
      now: fixedNow,
    );
    database.users.createUser(
      username: 'sfw_user',
      displayName: 'SFW User',
      passwordHash: passwordHash,
      allowAdult: false,
      now: fixedNow,
    );

    final adminCookie = await _login(
      app,
      username: 'admin',
      password: 'Password123!',
    );
    final sfwCookie = await _login(
      app,
      username: 'sfw_user',
      password: 'Password123!',
    );

    // Blocklist one SFW movie and one adult manga
    expect(
      (await _sendJson(
        app,
        'POST',
        '/api/v1/blocklist',
        cookie: adminCookie,
        body: <String, Object?>{
          'mediaType': 'movie',
          'providerId': 'tmdb',
          'externalId': '101',
          'title': 'Blocked SFW Movie',
          'isAdult': false,
        },
      )).statusCode,
      201,
    );
    expect(
      (await _sendJson(
        app,
        'POST',
        '/api/v1/blocklist',
        cookie: adminCookie,
        body: <String, Object?>{
          'mediaType': 'manga',
          'providerId': 'anilist',
          'externalId': '999',
          'title': 'Blocked Adult Manga',
          'isAdult': true,
        },
      )).statusCode,
      201,
    );

    // SFW user requesting SFW blocklisted movie -> 403 title_blocklisted
    final sfwBlocked = await _sendJson(
      app,
      'POST',
      '/api/v1/requests',
      cookie: sfwCookie,
      body: <String, Object?>{
        'mediaType': 'movie',
        'providerId': 'tmdb',
        'externalId': '101',
        'title': 'Blocked SFW Movie',
        'isAdult': false,
      },
    );
    expect(sfwBlocked.statusCode, 403);
    expect(
      ((jsonDecode(await sfwBlocked.readAsString()) as Map)['error']
          as Map)['code'],
      'title_blocklisted',
    );

    // SFW user requesting adult blocklisted manga -> 403 adult_policy_denied (does NOT leak blocklist!)
    final adultDenied = await _sendJson(
      app,
      'POST',
      '/api/v1/requests',
      cookie: sfwCookie,
      body: <String, Object?>{
        'mediaType': 'manga',
        'providerId': 'anilist',
        'externalId': '999',
        'title': 'Blocked Adult Manga',
        'isAdult': true,
      },
    );
    expect(adultDenied.statusCode, 403);
    expect(
      ((jsonDecode(await adultDenied.readAsString()) as Map)['error']
          as Map)['code'],
      'adult_policy_denied',
    );

    // Adult admin requesting adult blocklisted manga -> 403 title_blocklisted
    final adminBlocked = await _sendJson(
      app,
      'POST',
      '/api/v1/requests',
      cookie: adminCookie,
      body: <String, Object?>{
        'mediaType': 'manga',
        'providerId': 'anilist',
        'externalId': '999',
        'title': 'Blocked Adult Manga',
        'isAdult': true,
      },
    );
    expect(adminBlocked.statusCode, 403);
    expect(
      ((jsonDecode(await adminBlocked.readAsString()) as Map)['error']
          as Map)['code'],
      'title_blocklisted',
    );
  });

  test('createRequest applies matching Override Rule actions, honors explicit caller overrides, and respects AdultPolicy', () async {
    final fixedNow = DateTime.utc(2026, 12, 29, 12, 0);
    final database = UniseerrDatabase.inMemory()
      ..settings.set('allowAdultContent', 'true');
    final hasher = FakePasswordHasher();
    final capturedAdds = <Map<String, Object?>>[];
    final capturedHosts = <String>[];
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, allowAdultContent: true),
      database: database,
      passwordHasher: hasher,
      internalHttpClient: _fakeRadarrClient(
        capturedAdds: capturedAdds,
        capturedHosts: capturedHosts,
      ),
      clock: () => fixedNow,
    );
    addTearDown(app.close);

    final passwordHash = await hasher.hash('Password123!');
    database.users.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
      passwordHash: passwordHash,
      allowAdult: true,
      now: fixedNow,
    );
    final alice = database.users.createUser(
      username: 'alice',
      displayName: 'Alice',
      passwordHash: passwordHash,
      allowAdult: false,
      autoApprove: true,
      now: fixedNow,
    );

    database.instances.createInstance(
      id: 'radarr-main',
      kind: ServiceInstanceKind.radarr,
      name: 'Radarr Main',
      baseUrl: 'http://radarr-main:7878',
      apiKey: 'key-main',
      mediaTypes: const <MediaType>[MediaType.movie],
      isAdult: false,
      enabled: true,
      extra: const <String, Object?>{'isDefault': true},
      now: fixedNow,
    );
    database.instances.createInstance(
      id: 'radarr-jp',
      kind: ServiceInstanceKind.radarr,
      name: 'Radarr JP',
      baseUrl: 'http://radarr-jp:7878',
      apiKey: 'key-jp',
      mediaTypes: const <MediaType>[MediaType.movie],
      isAdult: false,
      enabled: true,
      now: fixedNow,
    );
    database.instances.createInstance(
      id: 'radarr-adult',
      kind: ServiceInstanceKind.radarr,
      name: 'Radarr Adult',
      baseUrl: 'http://radarr-adult:7878',
      apiKey: 'key-adult',
      mediaTypes: const <MediaType>[MediaType.movie],
      isAdult: true,
      enabled: true,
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

    // Priority 1 rule targeting adult instance (no isAdult condition — worst-case misconfig)
    expect(
      (await _sendJson(
        app,
        'POST',
        '/api/v1/override-rules',
        cookie: adminCookie,
        body: <String, Object?>{
          'name': 'Priority Adult',
          'priority': 1,
          'conditions': <String, Object?>{
            'mediaTypes': <String>['movie'],
            'genres': <String>['Sci-Fi'],
          },
          'actions': <String, Object?>{
            'targetInstanceId': 'radarr-adult',
            'tags': <String>['adult-rule'],
          },
        },
      )).statusCode,
      201,
    );

    // Priority 10 rule routing Sci-Fi JP movies to radarr-jp with profile, rootFolder, tags, translate
    expect(
      (await _sendJson(
        app,
        'POST',
        '/api/v1/override-rules',
        cookie: adminCookie,
        body: <String, Object?>{
          'name': 'JP Sci-Fi Rule',
          'priority': 10,
          'conditions': <String, Object?>{
            'mediaTypes': <String>['movie'],
            'providerIds': <String>['tmdb'],
            'genres': <String>['Sci-Fi'],
            'languages': <String>['ja'],
            'userIds': <int>[alice.id],
          },
          'actions': <String, Object?>{
            'targetInstanceId': 'radarr-jp',
            'qualityProfileId': '7',
            'rootFolderPath': '/movies/jp',
            'tags': <String>['rule-jp'],
            'translate': true,
          },
        },
      )).statusCode,
      201,
    );

    // 1) SFW Alice requests Sci-Fi JP movie -> skips priority-1 adult rule, applies priority-10 rule!
    final aliceReq = await _sendJson(
      app,
      'POST',
      '/api/v1/requests',
      cookie: aliceCookie,
      body: <String, Object?>{
        'mediaType': 'movie',
        'providerId': 'tmdb',
        'externalId': '42',
        'title': 'Japanese Sci-Fi Film',
        'isAdult': false,
        'genres': <String>['Sci-Fi'],
        'languages': <String>['ja'],
      },
    );
    final aliceBody = await aliceReq.readAsString();
    expect(aliceReq.statusCode, 201, reason: aliceBody);
    final aliceJson = jsonDecode(aliceBody) as Map<String, Object?>;
    expect(aliceJson['translate'], isTrue);
    expect(aliceJson['fulfillmentInstanceId'], 'radarr-jp');
    expect(capturedHosts.single, 'radarr-jp');
    expect(capturedAdds.single['qualityProfileId'], 7);
    expect(capturedAdds.single['rootFolderPath'], '/movies/jp');
    // Both 'rule-jp' and 'keigosub' tags created and attached
    expect((capturedAdds.single['tags'] as List).length, 2);

    // 2) Admin requests on behalf of Alice WITH explicit caller overrides -> caller overrides win
    final overrideReq = await _sendJson(
      app,
      'POST',
      '/api/v1/requests',
      cookie: adminCookie,
      body: <String, Object?>{
        'mediaType': 'movie',
        'providerId': 'tmdb',
        'externalId': '43',
        'title': 'Explicit Override Film',
        'isAdult': false,
        'requestedByUserId': alice.id,
        'genres': <String>['Sci-Fi'],
        'languages': <String>['ja'],
        'targetInstanceId': 'radarr-main',
        'qualityProfileId': 2,
        'rootFolderPath': '/movies/manual',
        'tags': <String>['manual-tag'],
        'translate': false,
      },
    );
    final overrideBody = await overrideReq.readAsString();
    expect(overrideReq.statusCode, 201, reason: overrideBody);
    final overrideJson = jsonDecode(overrideBody) as Map<String, Object?>;
    expect(overrideJson['translate'], isFalse);
    expect(overrideJson['fulfillmentInstanceId'], 'radarr-main');
    expect(capturedHosts.last, 'radarr-main');
    expect(capturedAdds.last['qualityProfileId'], 2);
    expect(capturedAdds.last['rootFolderPath'], '/movies/manual');
    expect((capturedAdds.last['tags'] as List).length, 1);

    // 3) Admin rule targeting movie instance applied to incompatible mediaType fails with 400
    expect(
      (await _sendJson(
        app,
        'POST',
        '/api/v1/override-rules',
        cookie: adminCookie,
        body: <String, Object?>{
          'name': 'Bad Audio Route',
          'priority': 2,
          'conditions': <String, Object?>{
            'mediaTypes': <String>['audio'],
          },
          'actions': <String, Object?>{'targetInstanceId': 'radarr-jp'},
        },
      )).statusCode,
      201,
    );
    final badDomainReq = await _sendJson(
      app,
      'POST',
      '/api/v1/requests',
      cookie: aliceCookie,
      body: <String, Object?>{
        'mediaType': 'audio',
        'providerId': 'sample',
        'externalId': 'AUD1',
        'title': 'Misrouted Audio',
        'isAdult': false,
      },
    );
    expect(badDomainReq.statusCode, 400);
  });

  test(
    'DiscoverService surfaces isBlocklisted and blocklisted availabilityStatus',
    () async {
      final fixedNow = DateTime.utc(2026, 12, 29, 12, 0);
      final database = UniseerrDatabase.inMemory()
        ..settings.set('allowAdultContent', 'true');
      final hasher = FakePasswordHasher();
      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          tmdbApiKey: 'tmdb-key',
          anilistEnabled: false,
        ),
        database: database,
        passwordHasher: hasher,
        metadataHttpClient: MockClient((request) async {
          if (request.url.path.endsWith('/movie/101')) {
            return http.Response(
              jsonEncode(<String, Object?>{
                'id': 101,
                'title': 'Blocked Movie Detail',
                'overview': 'Overview',
                'adult': false,
              }),
              200,
            );
          }
          if (request.url.path.endsWith('/movie/202')) {
            return http.Response(
              jsonEncode(<String, Object?>{
                'id': 202,
                'title': 'Blocked Available Movie',
                'overview': 'Overview',
                'adult': false,
              }),
              200,
            );
          }
          return http.Response('{}', 404);
        }),
        clock: () => fixedNow,
      );
      addTearDown(app.close);

      final passwordHash = await hasher.hash('Password123!');
      final admin = database.users.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
        passwordHash: passwordHash,
        allowAdult: true,
        now: fixedNow,
      );

      app.blocklistService.addItem(
        admin: admin,
        serverAllowAdult: true,
        payload: <String, Object?>{
          'mediaType': 'movie',
          'providerId': 'tmdb',
          'externalId': '101',
          'title': 'Blocked Movie Detail',
          'isAdult': false,
        },
      );
      app.blocklistService.addItem(
        admin: admin,
        serverAllowAdult: true,
        payload: <String, Object?>{
          'mediaType': 'movie',
          'providerId': 'tmdb',
          'externalId': '202',
          'title': 'Blocked Available Movie',
          'isAdult': false,
        },
      );
      database.library.upsertLibraryItem(
        id: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '202',
        ),
        title: 'Blocked Available Movie',
        isAdult: false,
      );

      final blockedDetail = await app.discoverService.getItemDetail(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '101',
        ),
        serverAllowAdult: true,
        userAllowAdult: false,
      );
      expect(blockedDetail['isBlocklisted'], isTrue);
      expect(blockedDetail['availabilityStatus'], 'blocklisted');

      final availableBlockedDetail = await app.discoverService.getItemDetail(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '202',
        ),
        serverAllowAdult: true,
        userAllowAdult: false,
      );
      expect(availableBlockedDetail['isBlocklisted'], isTrue);
      expect(availableBlockedDetail['availabilityStatus'], 'available');
    },
  );

  test('OpenAPI ServiceInstance and /api/v1/instances schemas declare 4K, Scryer default, and defaultTags fields', () async {
    final spec = (await File(
      'docs/api/openapi.yaml',
    ).readAsString()).replaceAll('\r\n', '\n');

    String sectionBetween(String startMarker, String endMarker) {
      final start = spec.indexOf(startMarker);
      expect(start, greaterThanOrEqualTo(0), reason: 'Missing $startMarker');
      final end = spec.indexOf(endMarker, start + startMarker.length);
      expect(end, greaterThan(start), reason: 'Missing $endMarker');
      return spec.substring(start, end);
    }

    final serviceInstanceSchema = sectionBetween(
      '    ServiceInstance:\n',
      '    AppSettings:\n',
    );
    final postInstancesSection = sectionBetween(
      '  /api/v1/instances:\n',
      '  /api/v1/instances/{id}:\n',
    );
    final patchInstancesSection = sectionBetween(
      '  /api/v1/instances/{id}:\n',
      '    delete:\n',
    );

    for (final (label, block) in <(String, String)>[
      ('ServiceInstance schema', serviceInstanceSchema),
      ('POST /api/v1/instances', postInstancesSection),
      ('PATCH /api/v1/instances/{id}', patchInstancesSection),
    ]) {
      for (final field in const <String>[
        'is4k',
        'defaultScryerQualityProfileId',
        'defaultScryerLibraryId',
        'defaultTags',
      ]) {
        expect(
          RegExp('^\\s+$field:', multiLine: true).hasMatch(block),
          isTrue,
          reason: '$label must declare $field',
        );
      }
    }

    for (final clearField in const <String>[
      'clearDefaultScryerQualityProfileId',
      'clearDefaultScryerLibraryId',
    ]) {
      expect(
        RegExp(
          '^\\s+$clearField:',
          multiLine: true,
        ).hasMatch(patchInstancesSection),
        isTrue,
        reason: 'PATCH /api/v1/instances/{id} must declare $clearField',
      );
    }
  });
}
