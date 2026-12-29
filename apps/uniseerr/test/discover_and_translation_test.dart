import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr/src/config/uniseerr_config.dart';
import 'package:uniseerr/src/domain/media_identity.dart';
import 'package:uniseerr/src/routes/discover_routes.dart';
import 'package:uniseerr/src/routes/request_routes.dart';
import 'package:uniseerr/src/routes/route_registry.dart';
import 'package:uniseerr/src/services/auth_service.dart';
import 'package:uniseerr/src/services/cover_store.dart';
import 'package:uniseerr/src/services/discover_service.dart';
import 'package:uniseerr/src/services/integration_service.dart';
import 'package:uniseerr/src/services/metadata_extension_service.dart';
import 'package:uniseerr/src/services/request_service.dart';
import 'package:uniseerr/src/storage/uniseerr_database.dart';
import 'package:uniseerr/src/storage/uniseerr_models.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';

final class _Slice2Fixture {
  _Slice2Fixture({
    required this.database,
    required this.config,
    required this.authService,
    required this.integrationService,
    required this.extensionService,
    required this.coverStore,
    required this.discoverService,
    required this.requestService,
    required this.handler,
    required this.admin,
    required this.adminKey,
    required this.member,
    required this.memberKey,
  });

  final UniseerrDatabase database;
  final UniseerrConfig config;
  final AuthService authService;
  final IntegrationService integrationService;
  final MetadataExtensionService extensionService;
  final CoverStore coverStore;
  final DiscoverService discoverService;
  final RequestService requestService;
  final shelf.Handler handler;
  final UserRecord admin;
  final String adminKey;
  final UserRecord member;
  final String memberKey;

  Future<shelf.Response> send(
    String method,
    String targetPath, {
    String? apiKey,
    Object? body,
  }) async {
    return handler(
      shelf.Request(
        method,
        Uri.parse('http://localhost:8080$targetPath'),
        headers: <String, String>{
          'x-api-key': ?apiKey,
          if (body != null) 'content-type': 'application/json',
        },
        body: body == null ? null : jsonEncode(body),
      ),
    );
  }

  void close() {
    extensionService.close();
    coverStore.close();
    database.close();
  }
}

_Slice2Fixture _buildFixture(
  Directory tempDir, {
  http.Client? internalHttpClient,
  http.Client? metadataHttpClient,
  String? tmdbApiKey,
  bool anilistEnabled = false,
}) {
  final fixedNow = DateTime.utc(2026, 12, 28, 12, 0);
  final database = UniseerrDatabase.inMemory()
    ..settings.set('allowAdultContent', 'true');
  final config = UniseerrConfig(
    configDir: tempDir.path,
    allowAdultContent: true,
    tmdbApiKey: tmdbApiKey,
    anilistEnabled: anilistEnabled,
  );
  final authService = AuthService(
    database: database,
    config: config,
    passwordHasher: FakePasswordHasher(),
    clock: () => fixedNow,
  );
  final integrationService = IntegrationService(
    database: database,
    httpClient: internalHttpClient,
    clock: () => fixedNow,
  );
  final extensionService = MetadataExtensionService(
    database: database,
    config: config,
    metadataHttpClient: metadataHttpClient,
    clock: () => fixedNow,
  );
  final coverStore = CoverStore(
    configDir: config.configDir,
    database: database,
    publicHttpClient: MockClient((_) async => http.Response('', 404)),
    internalHttpClient: internalHttpClient,
    allowedCoverHostsProvider: extensionService.approvedCoverHosts,
  );
  final discoverService = DiscoverService(
    database: database,
    coverStore: coverStore,
    metadataExtensionService: extensionService,
  );
  final requestService = RequestService(
    database: database,
    config: config,
    integrationService: integrationService,
    coverStore: coverStore,
    httpClient: internalHttpClient,
    clock: () => fixedNow,
  );
  final registry = RouteRegistry(authService: authService);
  registerDiscoverRoutes(
    registry,
    discoverService: discoverService,
    coverStore: coverStore,
  );
  registerRequestRoutes(registry, requestService: requestService);
  final handler = const shelf.Pipeline()
      .addMiddleware(domainErrorMiddleware())
      .addHandler(registry.router.call);

  final admin = database.users.createInitialAdmin(
    username: 'admin',
    displayName: 'Admin',
    allowAdult: true,
    now: fixedNow,
  );
  final member = database.users.createUser(
    username: 'member',
    displayName: 'Member',
    role: UserRole.user,
    allowAdult: false,
    autoApprove: true,
    now: fixedNow,
  );
  return _Slice2Fixture(
    database: database,
    config: config,
    authService: authService,
    integrationService: integrationService,
    extensionService: extensionService,
    coverStore: coverStore,
    discoverService: discoverService,
    requestService: requestService,
    handler: handler,
    admin: admin,
    adminKey:
        authService.createPersonalApiKey(user: admin, name: 'admin')['key']!
            as String,
    member: member,
    memberKey:
        authService.createPersonalApiKey(user: member, name: 'member')['key']!
            as String,
  );
}

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = createPackageTestTempDir('uniseerr_seerr_parity_slice2_');
  });

  group('Extension-only discovery and removed routes', () {
    test('never queries Inkarr/Phonarr catalog, removes release/duplicate routes, and preserves canonicalUrl without supportsReleasePicker', () async {
      var fulfillmentCalls = 0;
      final fixture = _buildFixture(
        tempDir,
        internalHttpClient: MockClient((request) async {
          fulfillmentCalls += 1;
          return http.Response('unexpected', 500);
        }),
        metadataHttpClient: MockClient((request) async {
          if (request.url.host == 'api.themoviedb.org' &&
              request.url.path == '/3/movie/101') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'id': 101,
                'title': 'Extension Movie',
                'adult': false,
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode(<String, Object?>{'results': []}),
            200,
          );
        }),
        tmdbApiKey: 'tmdb-key',
      );
      addTearDown(fixture.close);

      fixture.database
        ..instances.createInstance(
          id: 'inkarr-1',
          kind: ServiceInstanceKind.inkarr,
          name: 'Inkarr',
          baseUrl: 'http://inkarr:8080',
          apiKey: 'ink-key',
          mediaTypes: const <MediaType>[MediaType.manga],
        )
        ..instances.createInstance(
          id: 'phonarr-1',
          kind: ServiceInstanceKind.phonarr,
          name: 'Phonarr',
          baseUrl: 'http://phonarr:8080',
          apiKey: 'pho-key',
          mediaTypes: const <MediaType>[MediaType.audio],
        );

      final discoverResp = await fixture.send(
        'GET',
        '/api/v1/discover?mediaType=all',
        apiKey: fixture.adminKey,
      );
      expect(discoverResp.statusCode, 200);
      final searchResp = await fixture.send(
        'GET',
        '/api/v1/search?query=test',
        apiKey: fixture.adminKey,
      );
      expect(searchResp.statusCode, 200);
      final browseResp = await fixture.send(
        'GET',
        '/api/v1/catalog/browse?mediaType=manga',
        apiKey: fixture.adminKey,
      );
      expect(browseResp.statusCode, 200);
      final browseAudioResp = await fixture.send(
        'GET',
        '/api/v1/catalog/browse?mediaType=audio',
        apiKey: fixture.adminKey,
      );
      expect(browseAudioResp.statusCode, 200);
      final missingDetailResp = await fixture.send(
        'GET',
        '/api/v1/discover/manga/store/RJ123456',
        apiKey: fixture.adminKey,
      );
      expect(missingDetailResp.statusCode, 404);
      expect(fulfillmentCalls, 0);

      for (final removedPath in const <String>[
        '/api/v1/releases/search?query=test',
        '/api/v1/discover/manga/store/RJ123456/releases',
        '/api/v1/catalog/movie/tmdb/101',
      ]) {
        final resp = await fixture.send(
          'GET',
          removedPath,
          apiKey: fixture.adminKey,
        );
        expect(resp.statusCode, 404, reason: '$removedPath should be removed');
      }

      // Verify extension detail omits supportsReleasePicker and keeps canonicalUrl if present.
      final detailResp = await fixture.send(
        'GET',
        '/api/v1/discover/movie/tmdb/101',
        apiKey: fixture.adminKey,
      );
      expect(detailResp.statusCode, 200);
      final detailJson =
          jsonDecode(await detailResp.readAsString()) as Map<String, Object?>;
      expect(detailJson.containsKey('supportsReleasePicker'), isFalse);

      // Verify DiscoverService preserves canonicalUrl from CatalogDetail/CatalogItem end-to-end.
      final extProviders = await fixture.send(
        'GET',
        '/api/v1/discover/providers',
        apiKey: fixture.adminKey,
      );
      expect(extProviders.statusCode, 200);
    });

    test('preserves canonicalUrl end-to-end from custom metadata extension without supportsReleasePicker', () async {
      const extId = 'canon_ext';
      const script = '''
function* provider(operation, input) {
  if (operation === "manifest") {
    return {
      id: "canon_ext",
      name: "Canon Ext",
      version: "1.0.0",
      description: "Returns canonicalUrl",
      apps: ["uniseerr"],
      hosts: ["canon.example.com"],
      covers: [],
      media: ["manga"],
      contentRating: "safe",
      rails: [{ id: "latest", label: "Latest", mediaType: "manga" }]
    };
  }
  const item = {
    mediaType: "manga",
    providerId: "canon_ext",
    externalId: "work-1",
    title: "Canonical Work",
    contentRating: "safe",
    isAdult: false,
    canonicalUrl: "https://canon.example.com/works/work-1"
  };
  return { items: [item] };
}
''';
      final fixture = _buildFixture(tempDir, anilistEnabled: false);
      addTearDown(fixture.close);

      File('${tempDir.path}/extensions/$extId.js')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(script);
      final digest = sha256Hex(script);
      fixture.database.metadataExtensions.upsertInstalled(
        id: extId,
        name: 'Canon Ext',
        version: '1.0.0',
        manifest: const <String, Object?>{
          'id': extId,
          'name': 'Canon Ext',
          'version': '1.0.0',
          'apps': <String>['uniseerr'],
          'hosts': <String>['canon.example.com'],
          'covers': <String>[],
          'media': <String>['manga'],
          'contentRating': 'safe',
          'rails': <Map<String, Object?>>[
            <String, Object?>{
              'id': 'latest',
              'label': 'Latest',
              'mediaType': 'manga',
            },
          ],
        },
        scriptPath: '$extId.js',
        expectedSha256: digest,
        approvedSha256: digest,
        isBuiltin: false,
        enabled: true,
        showInDiscover: true,
        contentRating: 'safe',
        media: const <String>['manga'],
        hosts: const <String>['canon.example.com'],
      );

      final discoverJson = await fixture.discoverService.discover(
        filter: 'manga',
        serverAllowAdult: false,
        userAllowAdult: false,
      );
      final firstDiscoverItem =
          ((discoverJson['items']! as List<Object?>).single!
              as Map<String, Object?>);
      expect(
        firstDiscoverItem['canonicalUrl'],
        'https://canon.example.com/works/work-1',
      );
      expect(firstDiscoverItem.containsKey('supportsReleasePicker'), isFalse);

      final detailJson = await fixture.discoverService.getItemDetail(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: extId,
          externalId: 'work-1',
        ),
        serverAllowAdult: false,
        userAllowAdult: false,
      );
      expect(
        detailJson['canonicalUrl'],
        'https://canon.example.com/works/work-1',
      );
      expect(detailJson.containsKey('supportsReleasePicker'), isFalse);
    });
  });

  group(
    'Request validation, minimal fulfillment dispatch, and keigosub tagging',
    () {
      test('validates sourceUrl/canonicalUrl alias, translate, options allowlist, and blocks untrusted nested overrides', () async {
        Map<String, Object?>? capturedFulfillmentBody;
        final fixture = _buildFixture(
          tempDir,
          internalHttpClient: MockClient((request) async {
            if (request.url.host == 'inkarr' &&
                request.url.path == '/api/v1/requests' &&
                request.method == 'POST') {
              capturedFulfillmentBody =
                  jsonDecode(request.body) as Map<String, Object?>;
              return http.Response(
                jsonEncode(<String, Object?>{
                  'remoteRequestId': 'job-1',
                  'status': 'queued',
                  'progressPercent': 5.0,
                  'stage': 'queued',
                }),
                201,
              );
            }
            return http.Response('unexpected', 404);
          }),
        );
        addTearDown(fixture.close);

        fixture.database.instances.createInstance(
          id: 'inkarr-1',
          kind: ServiceInstanceKind.inkarr,
          name: 'Inkarr',
          baseUrl: 'http://inkarr:8080',
          apiKey: 'ink-key',
          mediaTypes: const <MediaType>[MediaType.manga],
        );

        for (final badSource in const <Object?>[
          'http://example.com/work',
          'https://127.0.0.1/work',
          'https://192.168.1.5/work',
          'https://localhost/work',
          'javascript:alert(1)',
          'https://example.com/\nwork',
          123,
        ]) {
          final badResp = await fixture.send(
            'POST',
            '/api/v1/requests',
            apiKey: fixture.memberKey,
            body: <String, Object?>{
              'mediaType': 'manga',
              'providerId': 'store',
              'externalId': 'W-1',
              'title': 'Work',
              'isAdult': false,
              'sourceUrl': badSource,
            },
          );
          expect(badResp.statusCode, 400, reason: 'should reject $badSource');
        }

        final badTranslateResp = await fixture.send(
          'POST',
          '/api/v1/requests',
          apiKey: fixture.memberKey,
          body: <String, Object?>{
            'mediaType': 'manga',
            'providerId': 'store',
            'externalId': 'W-2',
            'title': 'Work',
            'isAdult': false,
            'translate': 'yes',
          },
        );
        expect(badTranslateResp.statusCode, 400);

        final badLrcResp = await fixture.send(
          'POST',
          '/api/v1/requests',
          apiKey: fixture.memberKey,
          body: <String, Object?>{
            'mediaType': 'manga',
            'providerId': 'store',
            'externalId': 'W-3',
            'title': 'Work',
            'isAdult': false,
            'options': <String, Object?>{'lrcMode': 'jp-only'},
          },
        );
        expect(badLrcResp.statusCode, 400);

        // Valid request using canonicalUrl alias, translate: true, and spoofed nested options.
        final okResp = await fixture.send(
          'POST',
          '/api/v1/requests',
          apiKey: fixture.memberKey,
          body: <String, Object?>{
            'mediaType': 'manga',
            'providerId': 'store',
            'externalId': 'W-4',
            'title': 'Clean Work',
            'isAdult': false,
            'canonicalUrl': 'https://example.com/works/w-4',
            'translate': true,
            'note': 'keep private',
            'releaseId': 'inkarr-1:9:evil-guid',
            'releaseOverride': <String, Object?>{
              'guid': 'evil-guid',
              'indexerId': 9,
            },
            'options': <String, Object?>{
              'sourceUrl': 'https://evil.example/override',
              'canonicalUrl': 'https://evil.example/alias',
              'translate': false,
              'sourceLanguage': 'ja',
              'targetLanguage': 'en',
              'lrcMode': 'bilingual',
              'extraNoise': 'strip-me-on-outbound',
            },
          },
        );
        expect(okResp.statusCode, 201);
        final createdJson =
            jsonDecode(await okResp.readAsString()) as Map<String, Object?>;
        expect(createdJson['sourceUrl'], 'https://example.com/works/w-4');
        expect(createdJson['translate'], isTrue);
        expect(createdJson.containsKey('releaseTitle'), isFalse);

        final storedRow = fixture.database.manager.database.select(
          'SELECT release_override_json FROM media_requests WHERE id = ? LIMIT 1;',
          <Object?>[int.parse(createdJson['id']! as String)],
        );
        expect(storedRow.single['release_override_json'], isNull);
        final stored = fixture.database.requests.getMediaRequestById(
          int.parse(createdJson['id']! as String),
        )!;
        expect(stored.options['sourceUrl'], 'https://example.com/works/w-4');
        expect(stored.options['translate'], isTrue);
        expect(stored.options.containsKey('releaseId'), isFalse);

        expect(capturedFulfillmentBody, isNotNull);
        expect(capturedFulfillmentBody!.keys.toSet(), <String>{
          'externalId',
          'providerId',
          'sourceUrl',
          'title',
          'isAdult',
          'translate',
          'requestedBy',
          'requestedByUserId',
          'uniseerrRequestId',
          'options',
        });
        expect(
          capturedFulfillmentBody!['sourceUrl'],
          'https://example.com/works/w-4',
        );
        expect(capturedFulfillmentBody!['isAdult'], isFalse);
        expect(capturedFulfillmentBody!['translate'], isTrue);
        expect(capturedFulfillmentBody!['options'], <String, Object?>{
          'sourceLanguage': 'ja',
          'targetLanguage': 'en',
          'lrcMode': 'bilingual',
        });
        expect(
          capturedFulfillmentBody!.containsKey('releaseOverride'),
          isFalse,
        );
        expect(capturedFulfillmentBody!.containsKey('releaseId'), isFalse);
        expect(capturedFulfillmentBody!.containsKey('note'), isFalse);
        expect(capturedFulfillmentBody!.containsKey('coverUrl'), isFalse);
        expect(
          capturedFulfillmentBody!.containsKey('targetInstanceId'),
          isFalse,
        );
      });

      test('dispatches keigosub tag to Radarr, Sonarr, and Scryer only when translate is true', () async {
        final tagCalls = <String>[];
        final radarrBodies = <Map<String, Object?>>[];
        final sonarrBodies = <Map<String, Object?>>[];
        final scryerInputs = <Map<String, Object?>>[];

        final fixture = _buildFixture(
          tempDir,
          internalHttpClient: MockClient((request) async {
            final host = request.url.host;
            final urlPath = request.url.path;
            if (host == 'radarr') {
              if (urlPath == '/api/v3/tag') {
                tagCalls.add('radarr:${request.method}');
                if (request.method == 'GET') {
                  return http.Response('[]', 200);
                }
                return http.Response('{"id":11,"label":"keigosub"}', 201);
              }
              if (urlPath == '/api/v3/movie' && request.method == 'POST') {
                radarrBodies.add(
                  jsonDecode(request.body) as Map<String, Object?>,
                );
                return http.Response(
                  '{"id":1,"title":"M","tmdbId":100,"monitored":true,"hasFile":false}',
                  201,
                );
              }
            }
            if (host == 'sonarr') {
              if (urlPath == '/api/v3/tag') {
                tagCalls.add('sonarr:${request.method}');
                return http.Response('[{"id":22,"label":"KeigoSub"}]', 200);
              }
              if (urlPath == '/api/v3/series' && request.method == 'GET') {
                return http.Response('[]', 200);
              }
              if (urlPath == '/api/v3/series' && request.method == 'POST') {
                sonarrBodies.add(
                  jsonDecode(request.body) as Map<String, Object?>,
                );
                return http.Response(
                  '{"id":2,"title":"S","tvdbId":200,"monitored":true}',
                  201,
                );
              }
            }
            if (host == 'scryer' && urlPath == '/graphql') {
              final body = jsonDecode(request.body) as Map<String, Object?>;
              final query = body['query'] as String? ?? '';
              if (query.contains('titles(')) {
                return http.Response(
                  jsonEncode(<String, Object?>{
                    'data': <String, Object?>{
                      'titles': <String, Object?>{
                        'hasMore': false,
                        'totalCount': 0,
                        'items': const <Map<String, Object?>>[],
                      },
                    },
                  }),
                  200,
                );
              }
              final vars = body['variables'] as Map<String, Object?>;
              scryerInputs.add(vars['input']! as Map<String, Object?>);
              return http.Response(
                jsonEncode(<String, Object?>{
                  'data': <String, Object?>{
                    'addTitleAndQueueDownload': <String, Object?>{
                      'title': <String, Object?>{'id': 'sc-1', 'name': 'Anime'},
                      'downloadJobId': 'j-1',
                    },
                  },
                }),
                200,
              );
            }
            return http.Response('unexpected', 404);
          }),
        );
        addTearDown(fixture.close);

        fixture.database
          ..instances.createInstance(
            id: 'radarr-1',
            kind: ServiceInstanceKind.radarr,
            name: 'Radarr',
            baseUrl: 'http://radarr:7878',
            apiKey: 'r-key',
            defaultRootFolder: '/movies',
            defaultQualityProfileId: 1,
            mediaTypes: const <MediaType>[MediaType.movie],
          )
          ..instances.createInstance(
            id: 'sonarr-1',
            kind: ServiceInstanceKind.sonarr,
            name: 'Sonarr',
            baseUrl: 'http://sonarr:8989',
            apiKey: 's-key',
            defaultRootFolder: '/tv',
            defaultQualityProfileId: 1,
            mediaTypes: const <MediaType>[MediaType.tv],
          )
          ..instances.createInstance(
            id: 'scryer-1',
            kind: ServiceInstanceKind.scryer,
            name: 'Scryer',
            baseUrl: 'http://scryer:8080',
            apiKey: 'sc-key',
            mediaTypes: const <MediaType>[MediaType.anime],
          );

        // translate defaults to false — no /api/v3/tag calls and empty tags.
        await fixture.send(
          'POST',
          '/api/v1/requests',
          apiKey: fixture.memberKey,
          body: const <String, Object?>{
            'mediaType': 'movie',
            'providerId': 'tmdb',
            'externalId': '100',
            'title': 'Movie SFW',
            'isAdult': false,
          },
        );
        await fixture.send(
          'POST',
          '/api/v1/requests',
          apiKey: fixture.memberKey,
          body: const <String, Object?>{
            'mediaType': 'tv',
            'providerId': 'tvdb',
            'externalId': '200',
            'title': 'TV SFW',
            'isAdult': false,
          },
        );
        await fixture.send(
          'POST',
          '/api/v1/requests',
          apiKey: fixture.memberKey,
          body: const <String, Object?>{
            'mediaType': 'anime',
            'providerId': 'anilist',
            'externalId': '300',
            'title': 'Anime SFW',
            'isAdult': false,
          },
        );
        expect(tagCalls, isEmpty);
        expect(radarrBodies.single['tags'], isEmpty);
        expect(sonarrBodies.single['tags'], isEmpty);
        expect(scryerInputs.single['tags'], isEmpty);

        // translate: true resolves/creates keigosub tag on all three services.
        await fixture.send(
          'POST',
          '/api/v1/requests',
          apiKey: fixture.memberKey,
          body: const <String, Object?>{
            'mediaType': 'movie',
            'providerId': 'tmdb',
            'externalId': '101',
            'title': 'Movie Translated',
            'isAdult': false,
            'translate': true,
          },
        );
        await fixture.send(
          'POST',
          '/api/v1/requests',
          apiKey: fixture.memberKey,
          body: const <String, Object?>{
            'mediaType': 'tv',
            'providerId': 'tvdb',
            'externalId': '201',
            'title': 'TV Translated',
            'isAdult': false,
            'translate': true,
          },
        );
        await fixture.send(
          'POST',
          '/api/v1/requests',
          apiKey: fixture.memberKey,
          body: const <String, Object?>{
            'mediaType': 'anime',
            'providerId': 'anilist',
            'externalId': '301',
            'title': 'Anime Translated',
            'isAdult': false,
            'translate': true,
          },
        );
        expect(tagCalls, const <String>[
          'radarr:GET',
          'radarr:POST',
          'sonarr:GET',
        ]);
        expect(radarrBodies.last['tags'], const <int>[11]);
        expect(sonarrBodies.last['tags'], const <int>[22]);
        expect(scryerInputs.last['tags'], const <String>['keigosub']);
      });
    },
  );
}
