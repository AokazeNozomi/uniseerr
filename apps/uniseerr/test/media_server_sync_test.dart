import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr/src/app.dart';
import 'package:uniseerr/src/config/uniseerr_config.dart';
import 'package:uniseerr/src/domain/media_identity.dart';
import 'package:uniseerr/src/services/portal_serializers.dart';
import 'package:uniseerr/src/storage/uniseerr_database.dart';
import 'package:uniseerr/src/storage/uniseerr_models.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';

final Uint8List _validPng = Uint8List.fromList(<int>[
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

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = createPackageTestTempDir('uniseerr_seerr_parity_slice3_');
  });

  test('syncAll syncs only Media Servers (jellyfin, komga, shoko) and skips all *arr instances', () async {
    final requestedHosts = <String>[];
    final fixedNow = DateTime.utc(2026, 12, 28, 12, 0);
    final database = UniseerrDatabase.inMemory()
      ..instances.createInstance(
        id: 'jf-1',
        kind: ServiceInstanceKind.jellyfin,
        name: 'Jellyfin',
        baseUrl: 'http://jellyfin:8096',
        apiKey: 'jf-key',
      )
      ..instances.createInstance(
        id: 'komga-1',
        kind: ServiceInstanceKind.komga,
        name: 'Komga',
        baseUrl: 'http://komga:25600',
        apiKey: 'komga-key',
      )
      ..instances.createInstance(
        id: 'shoko-1',
        kind: ServiceInstanceKind.shoko,
        name: 'Shoko',
        baseUrl: 'http://shoko:8111',
        apiKey: 'shoko-key',
      )
      ..instances.createInstance(
        id: 'radarr-1',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr',
        baseUrl: 'http://radarr:7878',
        apiKey: 'r-key',
      )
      ..instances.createInstance(
        id: 'sonarr-1',
        kind: ServiceInstanceKind.sonarr,
        name: 'Sonarr',
        baseUrl: 'http://sonarr:8989',
        apiKey: 's-key',
      )
      ..instances.createInstance(
        id: 'whisparr-1',
        kind: ServiceInstanceKind.whisparr,
        name: 'Whisparr',
        baseUrl: 'http://whisparr:6969',
        apiKey: 'w-key',
        isAdult: true,
      )
      ..instances.createInstance(
        id: 'scryer-1',
        kind: ServiceInstanceKind.scryer,
        name: 'Scryer',
        baseUrl: 'http://scryer:8080',
        apiKey: 'sc-key',
      )
      ..instances.createInstance(
        id: 'inkarr-1',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr',
        baseUrl: 'http://inkarr:8092',
        apiKey: 'ink-key',
      )
      ..instances.createInstance(
        id: 'phonarr-1',
        kind: ServiceInstanceKind.phonarr,
        name: 'Phonarr',
        baseUrl: 'http://phonarr:8090',
        apiKey: 'pho-key',
      );

    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, allowAdultContent: true),
      database: database,
      passwordHasher: FakePasswordHasher(),
      clock: () => fixedNow,
      internalHttpClient: MockClient((request) async {
        requestedHosts.add(request.url.host);
        if (request.url.host == 'jellyfin' && request.url.path == '/Items') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'Items': <Map<String, Object?>>[
                <String, Object?>{
                  'Id': 'jf-10',
                  'Name': 'Synced Film',
                  'Type': 'Movie',
                  'ProviderIds': <String, Object?>{'Tmdb': '10'},
                },
              ],
            }),
            200,
          );
        }
        if (request.url.host == 'komga' &&
            request.url.path == '/api/v1/series') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'content': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'km-20',
                  'name': 'Synced Comic',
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
        if (request.url.host == 'shoko' &&
            request.url.path == '/api/v3/Series') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'List': <Map<String, Object?>>[
                <String, Object?>{
                  'IDs': <String, Object?>{'ID': 30, 'AniDB': 300},
                  'Name': 'Synced Anime',
                  'Size': 12,
                },
              ],
            }),
            200,
          );
        }
        return http.Response('unexpected ${request.url}', 500);
      }),
    );
    addTearDown(app.close);

    final summary = await app.librarySyncService.syncAll();
    expect(summary['synced'], 3);
    final instances = (summary['instances']! as List<Object?>)
        .cast<Map<String, Object?>>();
    expect(instances.map((entry) => entry['kind']).toSet(), const <String>{
      'jellyfin',
      'komga',
      'shoko',
    });
    expect(requestedHosts.toSet(), const <String>{
      'jellyfin',
      'komga',
      'shoko',
    });
    expect(
      database.library.getLibraryItem(
        CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '10',
        ),
      ),
      isNotNull,
    );
    expect(
      database.library.getLibraryItem(
        CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'komga',
          externalId: 'km-20',
        ),
      ),
      isNotNull,
    );
    expect(
      database.library.getLibraryItem(
        CanonicalMediaId(
          mediaType: MediaType.anime,
          providerId: 'anidb',
          externalId: '300',
        ),
      ),
      isNotNull,
    );
  });

  test('removed library action/extras and instance capabilities routes return 404 while POST /instances/<id>/test still works for Inkarr/Phonarr', () async {
    final fixedNow = DateTime.utc(2026, 12, 28, 12, 0);
    final database = UniseerrDatabase.inMemory()
      ..instances.createInstance(
        id: 'inkarr-1',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr',
        baseUrl: 'http://inkarr:8092',
        apiKey: 'ink-key',
      )
      ..instances.createInstance(
        id: 'phonarr-1',
        kind: ServiceInstanceKind.phonarr,
        name: 'Phonarr',
        baseUrl: 'http://phonarr:8090',
        apiKey: 'pho-key',
      );
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path),
      database: database,
      passwordHasher: FakePasswordHasher(),
      clock: () => fixedNow,
      internalHttpClient: MockClient((request) async {
        if (request.url.path == '/api/v1/system/status') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'appName': request.url.host == 'inkarr' ? 'Inkarr' : 'Phonarr',
              'version': '0.5.0',
              'mediaType': request.url.host == 'inkarr' ? 'manga' : 'audio',
              'capabilities': const <String>['requests'],
              'providers': const <Object?>[],
            }),
            200,
          );
        }
        return http.Response('unexpected', 404);
      }),
    );
    addTearDown(app.close);

    final admin = database.users.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
      allowAdult: true,
      now: fixedNow,
    );
    final adminKey =
        app.authService.createPersonalApiKey(user: admin, name: 'k')['key']!
            as String;

    final removedRoutes = <(String, String)>[
      ('POST', '/api/v1/library/manga/store/ITEM-1/actions/hydrate'),
      ('GET', '/api/v1/library/manga/store/ITEM-1/extras/file?id=a.png'),
      ('GET', '/api/v1/library/manga/store/ITEM-1/extras'),
      ('POST', '/api/v1/library/manga%3Astore%3AITEM-1/hydrate'),
      ('POST', '/api/v1/library/audio%3Astore%3AITEM-1/subtitles'),
      ('POST', '/api/v1/library/audio%3Astore%3AITEM-1/lrc'),
      ('GET', '/api/v1/library/audio%3Astore%3AITEM-1/extras/file?id=a.png'),
      ('GET', '/api/v1/library/audio%3Astore%3AITEM-1/extras'),
      ('GET', '/api/v1/instances/capabilities'),
    ];
    for (final (method, route) in removedRoutes) {
      final resp = await app.handler(
        shelf.Request(
          method,
          Uri.parse('http://localhost:8080$route'),
          headers: <String, String>{
            'x-api-key': adminKey,
            if (method == 'POST') 'content-type': 'application/json',
          },
          body: method == 'POST' ? '{}' : null,
        ),
      );
      expect(resp.statusCode, 404, reason: '$method $route should return 404');
    }

    for (final id in const <String>['inkarr-1', 'phonarr-1']) {
      final resp = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8080/api/v1/instances/$id/test'),
          headers: <String, String>{
            'x-api-key': adminKey,
            'content-type': 'application/json',
          },
          body: '{}',
        ),
      );
      expect(resp.statusCode, 200);
      final body =
          jsonDecode(await resp.readAsString()) as Map<String, Object?>;
      expect(body['ok'], isTrue);
    }
  });

  test('CoverStore rejects inkarr/phonarr origins and allows shoko with apikey header', () async {
    final seenHeaders = <String, Map<String, String>>{};
    final database = UniseerrDatabase.inMemory()
      ..instances.createInstance(
        id: 'inkarr-1',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr',
        baseUrl: 'http://inkarr:8092',
        apiKey: 'ink-key',
      )
      ..instances.createInstance(
        id: 'phonarr-1',
        kind: ServiceInstanceKind.phonarr,
        name: 'Phonarr',
        baseUrl: 'http://phonarr:8090',
        apiKey: 'pho-key',
      )
      ..instances.createInstance(
        id: 'shoko-1',
        kind: ServiceInstanceKind.shoko,
        name: 'Shoko',
        baseUrl: 'http://shoko:8111',
        apiKey: 'shoko-secret',
      );
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path),
      database: database,
      internalHttpClient: MockClient((request) async {
        seenHeaders[request.url.host] = request.headers;
        return http.Response.bytes(_validPng, 200);
      }),
    );
    addTearDown(app.close);

    for (final (instanceId, url) in const <(String, String)>[
      ('inkarr-1', 'http://inkarr:8092/api/v1/catalog/cover?ref=abc'),
      ('phonarr-1', 'http://phonarr:8090/api/v1/catalog/cover?ref=abc'),
    ]) {
      final tokenUrl = app.coverStore.registerCover(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'store',
          externalId: instanceId,
        ),
        isAdult: false,
        instanceId: instanceId,
        remoteUrl: url,
      );
      final token = tokenUrl.split('/').last;
      await expectLater(
        () => app.coverStore.fetchByToken(
          token: token,
          serverAllowAdult: false,
          userAllowAdult: false,
        ),
        throwsA(isA<ForbiddenError>()),
      );
    }

    final shokoTokenUrl = app.coverStore.registerCover(
      mediaId: CanonicalMediaId(
        mediaType: MediaType.anime,
        providerId: 'shoko',
        externalId: '30',
      ),
      isAdult: false,
      instanceId: 'shoko-1',
      remoteUrl: 'http://shoko:8111/api/v3/Image/Shoko/Primary/30',
    );
    final served = await app.coverStore.fetchByToken(
      token: shokoTokenUrl.split('/').last,
      serverAllowAdult: false,
      userAllowAdult: false,
    );
    expect(served.contentType, 'image/png');
    expect(seenHeaders['shoko']?['apikey'], 'shoko-secret');
    expect(seenHeaders.containsKey('inkarr'), isFalse);
    expect(seenHeaders.containsKey('phonarr'), isFalse);
  });

  test('PortalSerializers omits supportsReleasePicker and releaseTitle while emitting canonicalUrl', () {
    final now = DateTime.utc(2026, 12, 28, 12, 0);
    final serializedItem = PortalSerializers.mediaItem(
      CatalogItem(
        id: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'ext',
          externalId: '1',
        ),
        title: 'Work',
        contentRating: ContentRating.safe,
        isAdult: false,
        canonicalUrl: 'https://example.com/works/1',
      ),
    );
    expect(serializedItem.containsKey('supportsReleasePicker'), isFalse);
    expect(serializedItem['canonicalUrl'], 'https://example.com/works/1');

    final serializedReq = PortalSerializers.mediaRequest(
      MediaRequestRecord(
        id: 1,
        mediaType: MediaType.manga,
        providerId: 'ext',
        externalId: '1',
        title: 'Work',
        isAdult: false,
        status: RequestStatus.pending,
        progressPercent: 0,
        stage: 'pending',
        options: const <String, Object?>{'releaseTitle': 'Legacy Option'},
        createdAt: now,
        updatedAt: now,
      ),
    );
    expect(serializedReq.containsKey('releaseTitle'), isFalse);
  });
}
