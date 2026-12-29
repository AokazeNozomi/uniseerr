import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr/src/app.dart';
import 'package:uniseerr/src/clients/radarr_client.dart';
import 'package:uniseerr/src/clients/scryer_client.dart';
import 'package:uniseerr/src/clients/sonarr_client.dart';
import 'package:uniseerr/src/config/uniseerr_config.dart';
import 'package:uniseerr/src/domain/media_identity.dart';
import 'package:uniseerr/src/storage/uniseerr_database.dart';
import 'package:uniseerr/src/storage/uniseerr_models.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';

Future<shelf.Response> _send(
  UniseerrApp app,
  String method,
  String path, {
  String? apiKey,
  Object? body,
}) async {
  final isMutating = method == 'POST' || method == 'PUT' || method == 'PATCH';
  return app.handler(
    shelf.Request(
      method,
      Uri.parse('http://localhost:8080$path'),
      headers: <String, String>{
        'x-api-key': ?apiKey,
        if (isMutating || body != null) 'content-type': 'application/json',
      },
      body: body != null ? jsonEncode(body) : (isMutating ? '{}' : null),
    ),
  );
}

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = createPackageTestTempDir('uniseerr_seerr_parity_slice7_');
  });

  group('External client tag methods', () {
    test('RadarrClient.addTagToMovie merges tag preserving all movie fields and skips PUT when already tagged', () async {
      Map<String, Object?>? lastPutBody;
      var putCount = 0;
      var tags = <int>[2];
      final client = RadarrClient(
        baseUrl: 'http://radarr:7878',
        apiKey: 'radarr-key',
        httpClient: MockClient((request) async {
          if (request.method == 'GET' && request.url.path == '/api/v3/movie') {
            return http.Response(
              jsonEncode(<Map<String, Object?>>[
                <String, Object?>{
                  'id': 42,
                  'title': 'Spirited Film',
                  'tmdbId': 129,
                  'monitored': true,
                  'hasFile': true,
                  'qualityProfileId': 7,
                  'rootFolderPath': '/movies',
                  'tags': tags,
                  'customField': 'preserve-me',
                },
              ]),
              200,
            );
          }
          if (request.method == 'GET' && request.url.path == '/api/v3/tag') {
            return http.Response(
              jsonEncode(<Map<String, Object?>>[
                <String, Object?>{'id': 2, 'label': 'vip'},
              ]),
              200,
            );
          }
          if (request.method == 'POST' && request.url.path == '/api/v3/tag') {
            return http.Response(
              jsonEncode(<String, Object?>{'id': 9, 'label': 'keigosub'}),
              201,
            );
          }
          if (request.method == 'PUT' &&
              request.url.path == '/api/v3/movie/42') {
            putCount += 1;
            lastPutBody = jsonDecode(request.body) as Map<String, Object?>;
            tags = (lastPutBody!['tags'] as List).cast<int>();
            return http.Response(jsonEncode(lastPutBody), 202);
          }
          return http.Response('not found', 404);
        }),
      );
      addTearDown(client.close);

      await client.addTagToMovie(tmdbId: 129, tagLabel: 'keigosub');
      expect(putCount, 1);
      expect(lastPutBody!['tags'], <int>[2, 9]);
      expect(lastPutBody!['customField'], 'preserve-me');
      expect(lastPutBody!['qualityProfileId'], 7);
      expect(lastPutBody!['rootFolderPath'], '/movies');

      // Calling again when tag is already present skips PUT.
      await client.addTagToMovie(movieId: 42, tagLabel: 'vip');
      expect(putCount, 1);

      // Missing movie throws NotFoundError.
      await expectLater(
        client.addTagToMovie(tmdbId: 99999, tagLabel: 'keigosub'),
        throwsA(isA<NotFoundError>()),
      );
    });

    test('SonarrClient.addTagToSeries merges tag preserving fields, skips PUT when present, and throws NotFoundError when missing', () async {
      Map<String, Object?>? lastPutBody;
      var putCount = 0;
      var tags = <int>[3];
      final client = SonarrClient(
        baseUrl: 'http://sonarr:8989',
        apiKey: 'sonarr-key',
        httpClient: MockClient((request) async {
          if (request.method == 'GET' && request.url.path == '/api/v3/series') {
            final filterTvdb = request.url.queryParameters['tvdbId'];
            final all = <Map<String, Object?>>[
              <String, Object?>{
                'id': 77,
                'title': 'Example Series',
                'tvdbId': 81189,
                'monitored': true,
                'seasonFolder': true,
                'qualityProfileId': 4,
                'tags': tags,
                'preservedExtra': 'keep-this',
              },
            ];
            final filtered = filterTvdb != null
                ? all.where((e) => '${e['tvdbId']}' == filterTvdb).toList()
                : all;
            return http.Response(jsonEncode(filtered), 200);
          }
          if (request.method == 'GET' && request.url.path == '/api/v3/tag') {
            return http.Response(
              jsonEncode(<Map<String, Object?>>[
                <String, Object?>{'id': 3, 'label': 'anime'},
                <String, Object?>{'id': 11, 'label': 'keigosub'},
              ]),
              200,
            );
          }
          if (request.method == 'PUT' &&
              request.url.path == '/api/v3/series/77') {
            putCount += 1;
            lastPutBody = jsonDecode(request.body) as Map<String, Object?>;
            tags = (lastPutBody!['tags'] as List).cast<int>();
            return http.Response(jsonEncode(lastPutBody), 202);
          }
          return http.Response('not found', 404);
        }),
      );
      addTearDown(client.close);

      await client.addTagToSeries(tvdbId: 81189, tagLabel: 'keigosub');
      expect(putCount, 1);
      expect(lastPutBody!['tags'], <int>[3, 11]);
      expect(lastPutBody!['preservedExtra'], 'keep-this');

      // Already tagged -> skips PUT.
      await client.addTagToSeries(seriesId: 77, tagLabel: 'keigosub');
      expect(putCount, 1);

      // Missing series -> NotFoundError.
      await expectLater(
        client.addTagToSeries(tvdbId: 123456, tagLabel: 'keigosub'),
        throwsA(isA<NotFoundError>()),
      );
    });

    test('ScryerClient.addTagToTitle calls UpdateTitleTags GraphQL mutation with titleIds and add arrays', () async {
      Map<String, Object?>? capturedBody;
      final client = ScryerClient(
        baseUrl: 'http://scryer:8080',
        apiKey: 'scryer-key',
        httpClient: MockClient((request) async {
          if (request.method == 'POST' && request.url.path == '/graphql') {
            capturedBody = jsonDecode(request.body) as Map<String, Object?>;
            return http.Response(
              jsonEncode(<String, Object?>{
                'data': <String, Object?>{
                  'updateTitleTags': <Map<String, Object?>>[
                    <String, Object?>{
                      'id': 'title-abc',
                      'tags': <String>['keigosub'],
                    },
                  ],
                },
              }),
              200,
            );
          }
          return http.Response('not found', 404);
        }),
      );
      addTearDown(client.close);

      await client.addTagToTitle(titleId: 'title-abc', tag: 'keigosub');
      expect(capturedBody, isNotNull);
      final query = capturedBody!['query'] as String;
      expect(query, contains('mutation UpdateTitleTags'));
      expect(query, contains('updateTitleTags(input: \$input)'));
      final variables = capturedBody!['variables'] as Map<String, Object?>;
      expect(variables['input'], <String, Object?>{
        'titleIds': <String>['title-abc'],
        'add': <String>['keigosub'],
      });
    });
  });

  group('Post-request translation endpoints', () {
    test('POST /api/v1/requests/<id>/translate enforces permissions, AdultPolicy, terminal guards, idempotency, and dispatches per service kind', () async {
      final database = UniseerrDatabase.inMemory();
      var radarrPuts = 0;
      var sonarrPuts = 0;
      var scryerTagCalls = 0;
      Map<String, Object?>? inkarrPayload;

      final app = UniseerrApp.create(
        config: UniseerrConfig(configDir: tempDir.path, anilistEnabled: false),
        database: database,
        internalHttpClient: MockClient((request) async {
          if (request.url.host == 'radarr') {
            if (request.url.path == '/api/v3/movie') {
              return http.Response(
                jsonEncode(<Map<String, Object?>>[
                  <String, Object?>{
                    'id': 10,
                    'title': 'Movie A',
                    'tmdbId': 501,
                    'tags': <int>[],
                  },
                ]),
                200,
              );
            }
            if (request.url.path == '/api/v3/tag' && request.method == 'GET') {
              return http.Response(
                jsonEncode(<Map<String, Object?>>[
                  <String, Object?>{'id': 5, 'label': 'keigosub'},
                ]),
                200,
              );
            }
            if (request.url.path == '/api/v3/movie/10' &&
                request.method == 'PUT') {
              radarrPuts += 1;
              return http.Response(request.body, 202);
            }
          }
          if (request.url.host == 'sonarr') {
            if (request.url.path == '/api/v3/series' &&
                request.method == 'GET') {
              return http.Response(
                jsonEncode(<Map<String, Object?>>[
                  <String, Object?>{
                    'id': 20,
                    'title': 'Show B',
                    'tvdbId': 9001,
                    'tags': <int>[],
                  },
                ]),
                200,
              );
            }
            if (request.url.path == '/api/v3/tag' && request.method == 'GET') {
              return http.Response(
                jsonEncode(<Map<String, Object?>>[
                  <String, Object?>{'id': 5, 'label': 'keigosub'},
                ]),
                200,
              );
            }
            if (request.url.path == '/api/v3/series/20' &&
                request.method == 'PUT') {
              sonarrPuts += 1;
              return http.Response(request.body, 202);
            }
          }
          if (request.url.host == 'scryer' && request.url.path == '/graphql') {
            final body = jsonDecode(request.body) as Map<String, Object?>;
            final query = body['query'] as String;
            if (query.contains('UpdateTitleTags')) {
              scryerTagCalls += 1;
              return http.Response(
                jsonEncode(<String, Object?>{
                  'data': <String, Object?>{
                    'updateTitleTags': <Map<String, Object?>>[
                      <String, Object?>{
                        'id': 'scryer-t1',
                        'tags': <String>['keigosub'],
                      },
                    ],
                  },
                }),
                200,
              );
            }
            return http.Response(
              jsonEncode(<String, Object?>{
                'data': <String, Object?>{
                  'titles': <String, Object?>{
                    'hasMore': false,
                    'totalCount': 1,
                    'items': <Map<String, Object?>>[
                      <String, Object?>{
                        'id': 'scryer-t1',
                        'name': 'Anime C',
                        'facet': 'ANIME',
                        'monitored': true,
                        'externalIds': <Map<String, Object?>>[
                          <String, Object?>{
                            'source': 'anilist',
                            'value': '333',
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
          if (request.url.host == 'inkarr' &&
              request.method == 'POST' &&
              request.url.path == '/api/v1/requests') {
            inkarrPayload = jsonDecode(request.body) as Map<String, Object?>;
            return http.Response(
              jsonEncode(<String, Object?>{
                'remoteRequestId': 'remote-tr-1',
                'status': 'queued',
                'progressPercent': 0,
                'stage': 'queued',
              }),
              201,
            );
          }
          return http.Response('unexpected ${request.url}', 404);
        }),
      );
      addTearDown(app.close);

      database.settings.set('allowAdultContent', 'true');
      final admin = database.users.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
      );
      database.users.updateUser(admin.id, allowAdult: true);
      final owner = database.users.createUser(
        username: 'owner',
        displayName: 'Owner',
        allowAdult: false,
        autoApprove: false,
      );
      final otherUser = database.users.createUser(
        username: 'other',
        displayName: 'Other',
        allowAdult: false,
        autoApprove: false,
      );
      final autoApproveUser = database.users.createUser(
        username: 'power',
        displayName: 'Power',
        allowAdult: false,
        autoApprove: true,
      );

      final adminKey =
          app.authService.createPersonalApiKey(user: admin, name: 'a')['key']
              as String;
      final ownerKey =
          app.authService.createPersonalApiKey(user: owner, name: 'o')['key']
              as String;
      final otherKey =
          app.authService.createPersonalApiKey(
                user: otherUser,
                name: 'x',
              )['key']
              as String;
      final powerKey =
          app.authService.createPersonalApiKey(
                user: autoApproveUser,
                name: 'p',
              )['key']
              as String;

      database.instances.createInstance(
        id: 'radarr-1',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr',
        baseUrl: 'http://radarr:7878',
        apiKey: 'r-key',
      );
      database.instances.createInstance(
        id: 'sonarr-1',
        kind: ServiceInstanceKind.sonarr,
        name: 'Sonarr',
        baseUrl: 'http://sonarr:8989',
        apiKey: 's-key',
      );
      database.instances.createInstance(
        id: 'scryer-1',
        kind: ServiceInstanceKind.scryer,
        name: 'Scryer',
        baseUrl: 'http://scryer:8080',
        apiKey: 'sc-key',
      );
      database.instances.createInstance(
        id: 'inkarr-1',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr',
        baseUrl: 'http://inkarr:8686',
        apiKey: 'i-key',
      );

      final radarrReq = database.requests.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '501',
        ),
        title: 'Movie A',
        isAdult: false,
        requestedByUserId: owner.id,
        status: RequestStatus.available,
        fulfillmentInstanceId: 'radarr-1',
        remoteRequestId: '10',
      );
      final sonarrReq = database.requests.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.tv,
          providerId: 'tvdb',
          externalId: '9001',
        ),
        title: 'Show B',
        isAdult: false,
        requestedByUserId: owner.id,
        status: RequestStatus.submitted,
        fulfillmentInstanceId: 'sonarr-1',
        remoteRequestId: '20',
      );
      final scryerReq = database.requests.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.anime,
          providerId: 'anilist',
          externalId: '333',
        ),
        title: 'Anime C',
        isAdult: false,
        requestedByUserId: owner.id,
        status: RequestStatus.available,
        fulfillmentInstanceId: 'scryer-1',
      );
      final inkarrReq = database.requests.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'anilist',
          externalId: '444',
        ),
        title: 'Manga D',
        isAdult: false,
        requestedByUserId: owner.id,
        status: RequestStatus.available,
        fulfillmentInstanceId: 'inkarr-1',
        remoteRequestId: 'ink-job-99',
      );
      final pendingReq = database.requests.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '777',
        ),
        title: 'Pending Film',
        isAdult: false,
        requestedByUserId: owner.id,
        status: RequestStatus.pending,
      );
      final failedReq = database.requests.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '778',
        ),
        title: 'Failed Film',
        isAdult: false,
        requestedByUserId: owner.id,
        status: RequestStatus.failed,
      );
      final adultReq = database.requests.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'anilist',
          externalId: '999',
        ),
        title: 'Adult Work',
        isAdult: true,
        requestedByUserId: admin.id,
        status: RequestStatus.available,
      );

      // Unauthorized regular user (not owner, not autoApprove, not admin) -> 403.
      final forbidden = await _send(
        app,
        'POST',
        '/api/v1/requests/${radarrReq.id}/translate',
        apiKey: otherKey,
      );
      expect(forbidden.statusCode, 403);

      // autoApprove user without allowAdult -> 403 adult_policy_denied on adult request.
      final adultDenied = await _send(
        app,
        'POST',
        '/api/v1/requests/${adultReq.id}/translate',
        apiKey: powerKey,
      );
      expect(adultDenied.statusCode, 403);
      expect(await adultDenied.readAsString(), contains('adult_policy_denied'));

      // Failed / cancelled / denied -> 409 Conflict.
      final failedRes = await _send(
        app,
        'POST',
        '/api/v1/requests/${failedReq.id}/translate',
        apiKey: ownerKey,
      );
      expect(failedRes.statusCode, 409);

      // Pending request just persists translate: true without dispatching.
      final pendingRes = await _send(
        app,
        'POST',
        '/api/v1/requests/${pendingReq.id}/translate',
        apiKey: ownerKey,
      );
      expect(pendingRes.statusCode, 200);
      final pendingJson =
          jsonDecode(await pendingRes.readAsString()) as Map<String, Object?>;
      expect(pendingJson['translate'], isTrue);
      expect(radarrPuts, 0);

      // Owner dispatches Radarr tag + idempotency.
      final radarrRes1 = await _send(
        app,
        'POST',
        '/api/v1/requests/${radarrReq.id}/translate',
        apiKey: ownerKey,
      );
      expect(radarrRes1.statusCode, 200);
      expect(radarrPuts, 1);
      final radarrRes2 = await _send(
        app,
        'POST',
        '/api/v1/requests/${radarrReq.id}/translate',
        apiKey: adminKey,
      );
      expect(radarrRes2.statusCode, 200);
      expect(radarrPuts, 1);

      // autoApprove user (non-owner) dispatches Sonarr tag.
      final sonarrRes = await _send(
        app,
        'POST',
        '/api/v1/requests/${sonarrReq.id}/translate',
        apiKey: powerKey,
      );
      expect(sonarrRes.statusCode, 200);
      expect(sonarrPuts, 1);

      // Scryer resolves titleId via findTitleByExternalIds and calls updateTitleTags.
      final scryerRes = await _send(
        app,
        'POST',
        '/api/v1/requests/${scryerReq.id}/translate',
        apiKey: adminKey,
      );
      expect(scryerRes.statusCode, 200);
      expect(scryerTagCalls, 1);

      // Inkarr uses existing FulfillmentClient.createRequest with translateOnly + targetRemoteRequestId.
      final inkarrRes = await _send(
        app,
        'POST',
        '/api/v1/requests/${inkarrReq.id}/translate',
        apiKey: adminKey,
      );
      expect(inkarrRes.statusCode, 200);
      expect(inkarrPayload, isNotNull);
      expect(inkarrPayload!['translate'], isTrue);
      final sentOptions = inkarrPayload!['options'] as Map<String, Object?>;
      expect(sentOptions['translateOnly'], isTrue);
      expect(sentOptions['targetRemoteRequestId'], 'ink-job-99');
    });

    test('POST /api/v1/requests/translate dispatches immediately for admin/autoApprove and queues pending + dispatches translation on approve for regular users', () async {
      final database = UniseerrDatabase.inMemory();
      var radarrAddCalls = 0;
      var radarrPutCalls = 0;

      final app = UniseerrApp.create(
        config: UniseerrConfig(configDir: tempDir.path, anilistEnabled: false),
        database: database,
        internalHttpClient: MockClient((request) async {
          if (request.url.host == 'radarr') {
            if (request.url.path == '/api/v3/movie' &&
                request.method == 'POST') {
              radarrAddCalls += 1;
              return http.Response('{}', 500);
            }
            if (request.url.path == '/api/v3/movie' &&
                request.method == 'GET') {
              return http.Response(
                jsonEncode(<Map<String, Object?>>[
                  <String, Object?>{
                    'id': 31,
                    'title': 'Available Film',
                    'tmdbId': 601,
                    'tags': <int>[],
                  },
                  <String, Object?>{
                    'id': 32,
                    'title': 'Member Film',
                    'tmdbId': 602,
                    'tags': <int>[],
                  },
                ]),
                200,
              );
            }
            if (request.url.path == '/api/v3/tag' && request.method == 'GET') {
              return http.Response(
                jsonEncode(<Map<String, Object?>>[
                  <String, Object?>{'id': 5, 'label': 'keigosub'},
                ]),
                200,
              );
            }
            if (request.method == 'PUT' &&
                (request.url.path == '/api/v3/movie/31' ||
                    request.url.path == '/api/v3/movie/32')) {
              radarrPutCalls += 1;
              return http.Response(request.body, 202);
            }
          }
          return http.Response('unexpected', 404);
        }),
      );
      addTearDown(app.close);

      final admin = database.users.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
      );
      database.users.updateUser(admin.id, allowAdult: true);
      final member = database.users.createUser(
        username: 'member',
        displayName: 'Member',
        autoApprove: false,
      );
      final adminKey =
          app.authService.createPersonalApiKey(user: admin, name: 'a')['key']
              as String;
      final memberKey =
          app.authService.createPersonalApiKey(user: member, name: 'm')['key']
              as String;
      database.instances.createInstance(
        id: 'radarr-1',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr',
        baseUrl: 'http://radarr:7878',
        apiKey: 'r-key',
      );

      // Admin translation-only request dispatches immediately via tag addition.
      final adminRes = await _send(
        app,
        'POST',
        '/api/v1/requests/translate',
        apiKey: adminKey,
        body: <String, Object?>{
          'mediaType': 'movie',
          'providerId': 'tmdb',
          'externalId': '601',
          'title': 'Available Film',
          'isAdult': false,
        },
      );
      expect(adminRes.statusCode, 201);
      final adminBody =
          jsonDecode(await adminRes.readAsString()) as Map<String, Object?>;
      expect(adminBody['translate'], isTrue);
      expect(adminBody['status'], anyOf('available', 'queued'));
      expect(radarrPutCalls, 1);
      expect(radarrAddCalls, 0);

      // Regular user gets pending translation-only request; approving dispatches translation, NOT addMovie.
      final memberRes = await _send(
        app,
        'POST',
        '/api/v1/requests/translate',
        apiKey: memberKey,
        body: <String, Object?>{
          'mediaType': 'movie',
          'providerId': 'tmdb',
          'externalId': '602',
          'title': 'Member Film',
          'isAdult': false,
        },
      );
      expect(memberRes.statusCode, 201);
      final memberBody =
          jsonDecode(await memberRes.readAsString()) as Map<String, Object?>;
      expect(memberBody['status'], 'pending');
      expect(memberBody['translate'], isTrue);
      expect(radarrPutCalls, 1);

      final approveRes = await _send(
        app,
        'POST',
        '/api/v1/requests/${memberBody['id']}/approve',
        apiKey: adminKey,
        body: const <String, Object?>{},
      );
      expect(approveRes.statusCode, 200);
      expect(radarrPutCalls, 2);
      expect(radarrAddCalls, 0);
    });
  });

  group('Admin request edit, delete, and request-on-behalf', () {
    test('PATCH /api/v1/requests/<id>, DELETE /api/v1/requests/<id> preserving quota_usage_events, and requestedByUserId validation', () async {
      final database = UniseerrDatabase.inMemory();
      final app = UniseerrApp.create(
        config: UniseerrConfig(configDir: tempDir.path, anilistEnabled: false),
        database: database,
      );
      addTearDown(app.close);

      database.settings.set('allowAdultContent', 'true');
      final admin = database.users.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
      );
      database.users.updateUser(admin.id, allowAdult: true);
      final sfwUser = database.users.createUser(
        username: 'sfw',
        displayName: 'SFW User',
        allowAdult: false,
        autoApprove: false,
      );
      final disabledUser = database.users.createUser(
        username: 'inactive',
        displayName: 'Inactive',
        allowAdult: false,
        isActive: false,
      );

      final adminKey =
          app.authService.createPersonalApiKey(user: admin, name: 'a')['key']
              as String;
      final sfwKey =
          app.authService.createPersonalApiKey(user: sfwUser, name: 's')['key']
              as String;

      // Non-admin cannot pass requestedByUserId.
      final nonAdminBehalf = await _send(
        app,
        'POST',
        '/api/v1/requests',
        apiKey: sfwKey,
        body: <String, Object?>{
          'mediaType': 'movie',
          'providerId': 'tmdb',
          'externalId': '100',
          'title': 'Behalf Blocked',
          'isAdult': false,
          'requestedByUserId': admin.id,
        },
      );
      expect(nonAdminBehalf.statusCode, 403);

      // Admin cannot request for disabled user.
      final disabledBehalf = await _send(
        app,
        'POST',
        '/api/v1/requests',
        apiKey: adminKey,
        body: <String, Object?>{
          'mediaType': 'movie',
          'providerId': 'tmdb',
          'externalId': '101',
          'title': 'Disabled User Film',
          'isAdult': false,
          'requestedByUserId': disabledUser.id,
        },
      );
      expect(disabledBehalf.statusCode, 400);

      // Admin cannot request adult item for SFW target user -> 403 adult_policy_denied.
      final adultBehalf = await _send(
        app,
        'POST',
        '/api/v1/requests',
        apiKey: adminKey,
        body: <String, Object?>{
          'mediaType': 'movie',
          'providerId': 'tmdb',
          'externalId': '102',
          'title': 'Adult Film',
          'isAdult': true,
          'requestedByUserId': sfwUser.id,
        },
      );
      expect(adultBehalf.statusCode, 403);
      expect(await adultBehalf.readAsString(), contains('adult_policy_denied'));

      // Admin creates request on behalf of SFW user -> attributed to sfwUser + quota event recorded.
      final behalfRes = await _send(
        app,
        'POST',
        '/api/v1/requests',
        apiKey: adminKey,
        body: <String, Object?>{
          'mediaType': 'movie',
          'providerId': 'tmdb',
          'externalId': '103',
          'title': 'Behalf Film',
          'isAdult': false,
          'requestedByUserId': sfwUser.id,
        },
      );
      expect(behalfRes.statusCode, 201);
      final behalfJson =
          jsonDecode(await behalfRes.readAsString()) as Map<String, Object?>;
      expect(behalfJson['requestedBy'], '${sfwUser.id}');
      expect(behalfJson['requestedByUsername'], 'sfw');
      final quotaBefore = database.requests.countQuotaEventsSince(
        sfwUser.id,
        DateTime.utc(2020),
      );
      expect(quotaBefore, 1);

      // Register instances after creation so behalf request remains unassigned approved.
      database.instances.createInstance(
        id: 'radarr-sfw',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr SFW',
        baseUrl: 'http://radarr-sfw:7878',
        apiKey: 'r-key',
        mediaTypes: const <MediaType>[MediaType.movie],
        isAdult: false,
      );
      database.instances.createInstance(
        id: 'radarr-adult',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr Adult',
        baseUrl: 'http://radarr-adult:7878',
        apiKey: 'ra-key',
        mediaTypes: const <MediaType>[MediaType.movie],
        isAdult: true,
      );

      // Admin edits unassigned approved request created above.
      final patchRes = await _send(
        app,
        'PATCH',
        '/api/v1/requests/${behalfJson['id']}',
        apiKey: adminKey,
        body: <String, Object?>{
          'targetInstanceId': 'radarr-adult',
          'rootFolderPath': '/adult-movies',
          'qualityProfileId': 7,
          'tags': <String>['vip', 'remux'],
          'translate': true,
          'is4k': true,
          'note': 'Edited by admin',
        },
      );
      expect(patchRes.statusCode, 200);
      final patchedJson =
          jsonDecode(await patchRes.readAsString()) as Map<String, Object?>;
      expect(patchedJson['isAdult'], isTrue); // ratcheted from adult instance
      expect(patchedJson['is4k'], isTrue);
      expect(patchedJson['translate'], isTrue);
      expect(patchedJson['note'], 'Edited by admin');
      final storedPatched = database.requests.getMediaRequestById(
        int.parse(behalfJson['id'] as String),
      )!;
      expect(storedPatched.options['targetInstanceId'], 'radarr-adult');
      expect(storedPatched.options['rootFolderPath'], '/adult-movies');
      expect(storedPatched.options['qualityProfileId'], 7);
      expect(storedPatched.options['tags'], <String>['vip', 'remux']);

      // Non-admin cannot PATCH or DELETE.
      expect(
        (await _send(
          app,
          'PATCH',
          '/api/v1/requests/${behalfJson['id']}',
          apiKey: sfwKey,
          body: <String, Object?>{'note': 'hack'},
        )).statusCode,
        403,
      );
      expect(
        (await _send(
          app,
          'DELETE',
          '/api/v1/requests/${behalfJson['id']}',
          apiKey: sfwKey,
        )).statusCode,
        403,
      );

      // Admin cannot DELETE non-terminal request -> 409.
      final deleteActive = await _send(
        app,
        'DELETE',
        '/api/v1/requests/${behalfJson['id']}',
        apiKey: adminKey,
      );
      expect(deleteActive.statusCode, 409);

      // Mark terminal (cancelled) and DELETE -> 204, quota_usage_events preserved!
      database.requests.updateMediaRequest(
        storedPatched.id,
        status: RequestStatus.cancelled,
      );
      final deleteDone = await _send(
        app,
        'DELETE',
        '/api/v1/requests/${storedPatched.id}',
        apiKey: adminKey,
      );
      expect(deleteDone.statusCode, 204);
      expect(database.requests.getMediaRequestById(storedPatched.id), isNull);
      final quotaAfter = database.requests.countQuotaEventsSince(
        sfwUser.id,
        DateTime.utc(2020),
      );
      expect(quotaAfter, 1);

      // Cannot PATCH a submitted request -> 409.
      final submittedReq = database.requests.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '200',
        ),
        title: 'Active Film',
        isAdult: false,
        requestedByUserId: sfwUser.id,
        status: RequestStatus.submitted,
        fulfillmentInstanceId: 'radarr-sfw',
      );
      final patchSubmitted = await _send(
        app,
        'PATCH',
        '/api/v1/requests/${submittedReq.id}',
        apiKey: adminKey,
        body: <String, Object?>{'note': 'too late'},
      );
      expect(patchSubmitted.statusCode, 409);
    });

    test('Pass 1 regressions: dispatchRequest/translate atomicity, tags, tmdbId fallback, library adult ratchet, qualityProfileId <= 0', () async {
      final database = UniseerrDatabase.inMemory();
      database.settings.set('allowAdultContent', 'true');
      final capturedFulfillmentBodies = <Map<String, Object?>>[];
      Map<String, Object?>? capturedSonarrPut;
      List<String>? capturedScryerTags;
      var scryerTagMutations = 0;
      final radarrPutPaths = <String>[];
      var radarrAddTmdbId = 0;
      var translationCallCount = 0;
      var failNextTranslation = false;

      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          allowAdultContent: true,
          anilistEnabled: false,
        ),
        database: database,
        internalHttpClient: MockClient((request) async {
          if (request.url.host == 'inkarr-adult' &&
              request.url.path == '/api/v1/requests' &&
              request.method == 'POST') {
            translationCallCount += 1;
            if (failNextTranslation) {
              return http.Response('upstream error', 502);
            }
            final body = jsonDecode(request.body) as Map<String, Object?>;
            capturedFulfillmentBodies.add(body);
            return http.Response(
              jsonEncode(<String, Object?>{
                'remoteRequestId': 'rem-$translationCallCount',
                'status': 'submitted',
                'progressPercent': 5,
                'stage': 'queued',
              }),
              201,
            );
          }
          if (request.url.host == 'sonarr') {
            if (request.url.path == '/api/v3/series' &&
                request.method == 'GET') {
              return http.Response(
                jsonEncode(<Map<String, Object?>>[
                  <String, Object?>{
                    'id': 33,
                    'title': 'Existing Show',
                    'tvdbId': 5555,
                    'tags': <int>[1],
                    'seasons': <Map<String, Object?>>[
                      <String, Object?>{'seasonNumber': 1, 'monitored': false},
                    ],
                  },
                ]),
                200,
              );
            }
            if (request.url.path == '/api/v3/tag' && request.method == 'GET') {
              return http.Response(
                jsonEncode(<Map<String, Object?>>[
                  <String, Object?>{'id': 1, 'label': 'existing'},
                  <String, Object?>{'id': 2, 'label': 'default-tag'},
                  <String, Object?>{'id': 3, 'label': 'keigosub'},
                  <String, Object?>{'id': 4, 'label': 'req-tag'},
                ]),
                200,
              );
            }
            if (request.url.path == '/api/v3/series/33' &&
                request.method == 'PUT') {
              capturedSonarrPut =
                  jsonDecode(request.body) as Map<String, Object?>;
              return http.Response(request.body, 202);
            }
            if (request.url.path == '/api/v3/command' &&
                request.method == 'POST') {
              return http.Response(jsonEncode(<String, Object?>{'id': 1}), 201);
            }
          }
          if (request.url.host == 'scryer' && request.url.path == '/graphql') {
            final body = jsonDecode(request.body) as Map<String, Object?>;
            final query = body['query'] as String;
            if (query.contains('query Titles')) {
              return http.Response(
                jsonEncode(<String, Object?>{
                  'data': <String, Object?>{
                    'titles': <String, Object?>{
                      'hasMore': false,
                      'totalCount': 1,
                      'items': <Map<String, Object?>>[
                        <String, Object?>{
                          'id': 'scryer-1',
                          'name': 'Existing Anime',
                          'facet': 'ANIME',
                          'monitored': true,
                          'externalIds': <Map<String, Object?>>[
                            <String, Object?>{
                              'source': 'anilist',
                              'value': '999',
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
            if (query.contains('mutation UpdateTitle(')) {
              return http.Response(
                jsonEncode(<String, Object?>{
                  'data': <String, Object?>{
                    'updateTitle': <String, Object?>{
                      'id': 'scryer-1',
                      'name': 'Existing Anime',
                      'monitored': true,
                    },
                  },
                }),
                200,
              );
            }
            if (query.contains('mutation UpdateTitleTags')) {
              scryerTagMutations += 1;
              final input =
                  (body['variables'] as Map<String, Object?>)['input']
                      as Map<String, Object?>;
              capturedScryerTags = (input['add'] as List).cast<String>();
              return http.Response(
                jsonEncode(<String, Object?>{
                  'data': <String, Object?>{
                    'updateTitleTags': <Map<String, Object?>>[
                      <String, Object?>{
                        'id': 'scryer-1',
                        'tags': capturedScryerTags,
                      },
                    ],
                  },
                }),
                200,
              );
            }
            if (query.contains('mutation TriggerAcquisitionSearch')) {
              return http.Response(
                jsonEncode(<String, Object?>{
                  'data': <String, Object?>{
                    'triggerAcquisitionSearch': <String, Object?>{
                      'id': 'job-1',
                      'state': 'QUEUED',
                    },
                  },
                }),
                200,
              );
            }
          }
          if (request.url.host == 'radarr') {
            if (request.url.path == '/api/v3/movie' &&
                request.method == 'GET') {
              return http.Response(
                jsonEncode(<Map<String, Object?>>[
                  <String, Object?>{
                    'id': 88,
                    'title': 'Decoy AniList ID Movie',
                    'tmdbId': 88888,
                    'tags': <int>[],
                  },
                  <String, Object?>{
                    'id': 77,
                    'title': 'Cross Provider Movie',
                    'tmdbId': 550,
                    'tags': <int>[],
                  },
                ]),
                200,
              );
            }
            if (request.url.path == '/api/v3/movie' &&
                request.method == 'POST') {
              final body = jsonDecode(request.body) as Map<String, Object?>;
              radarrAddTmdbId = body['tmdbId'] as int;
              return http.Response(
                jsonEncode(<String, Object?>{'id': 77, 'tmdbId': 550}),
                201,
              );
            }
            if (request.url.path == '/api/v3/tag' && request.method == 'GET') {
              return http.Response(
                jsonEncode(<Map<String, Object?>>[
                  <String, Object?>{'id': 9, 'label': 'keigosub'},
                ]),
                200,
              );
            }
            if (request.url.path.startsWith('/api/v3/movie/') &&
                request.method == 'PUT') {
              radarrPutPaths.add(request.url.path);
              return http.Response(request.body, 202);
            }
          }
          return http.Response('not found: ${request.url}', 404);
        }),
      );
      addTearDown(app.close);

      final admin = database.users.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
        allowAdult: true,
      );
      final sfwUser = database.users.createUser(
        username: 'sfw',
        displayName: 'SFW',
        allowAdult: false,
      );
      database.instances.createInstance(
        id: 'inkarr-adult',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr Adult',
        baseUrl: 'http://inkarr-adult:8080',
        apiKey: 'i-key',
        mediaTypes: const <MediaType>[MediaType.manga],
        isAdult: true,
        enabled: true,
      );
      database.instances.createInstance(
        id: 'sonarr-main',
        kind: ServiceInstanceKind.sonarr,
        name: 'Sonarr Main',
        baseUrl: 'http://sonarr:8989',
        apiKey: 's-key',
        mediaTypes: const <MediaType>[MediaType.tv],
        defaultRootFolder: '/tv',
        defaultQualityProfileId: 1,
        extra: const <String, Object?>{
          'defaultTags': <String>['default-tag'],
        },
        enabled: true,
      );
      database.instances.createInstance(
        id: 'scryer-main',
        kind: ServiceInstanceKind.scryer,
        name: 'Scryer Main',
        baseUrl: 'http://scryer:8080',
        apiKey: 'sc-key',
        mediaTypes: const <MediaType>[MediaType.anime],
        extra: const <String, Object?>{
          'defaultTags': <String>['default-tag'],
        },
        enabled: true,
      );
      database.instances.createInstance(
        id: 'radarr-main',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr Main',
        baseUrl: 'http://radarr:7878',
        apiKey: 'r-key',
        mediaTypes: const <MediaType>[MediaType.movie],
        defaultRootFolder: '/movies',
        defaultQualityProfileId: 1,
        enabled: true,
      );

      // P2-B3/B6: qualityProfileId <= 0 rejected.
      final unassigned = database.requests.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'anilist',
          externalId: '301',
        ),
        title: 'Manga 301',
        isAdult: false,
        requestedByUserId: admin.id,
        status: RequestStatus.approved,
        stage: 'approved',
      );
      await expectLater(
        () => app.requestService.dispatchRequest(
          admin: admin,
          serverAllowAdult: true,
          requestId: unassigned.id,
          payload: const <String, Object?>{
            'targetInstanceId': 'inkarr-adult',
            'qualityProfileId': 0,
          },
        ),
        throwsA(isA<ValidationError>()),
      );

      // P2-B3/B6: dispatchRequest ratchets adult BEFORE calling Fulfillment and returns admin fields.
      final dispatched = await app.requestService.dispatchRequest(
        admin: admin,
        serverAllowAdult: true,
        requestId: unassigned.id,
        payload: const <String, Object?>{
          'targetInstanceId': 'inkarr-adult',
          'rootFolderPath': '/manga',
          'qualityProfileId': 5,
          'tags': <String>['custom'],
        },
      );
      expect(dispatched['isAdult'], isTrue);
      expect(dispatched['targetInstanceId'], 'inkarr-adult');
      expect(dispatched['rootFolderPath'], '/manga');
      expect(dispatched['qualityProfileId'], 5);
      expect(dispatched['tags'], <String>['custom']);
      expect(capturedFulfillmentBodies.last['isAdult'], isTrue);

      // P2-B3/B6: requestTranslationForExisting blocks stage == 'dispatching', clears flag on throw, and ratchets adult before dispatch.
      final dispatchingReq = database.requests.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'anilist',
          externalId: '302',
        ),
        title: 'Manga 302',
        isAdult: false,
        requestedByUserId: admin.id,
        status: RequestStatus.approved,
        stage: 'dispatching',
      );
      await expectLater(
        () => app.requestService.requestTranslationForExisting(
          actor: admin,
          serverAllowAdult: true,
          requestId: dispatchingReq.id,
        ),
        throwsA(isA<ConflictError>()),
      );

      final availManga = database.requests.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'anilist',
          externalId: '303',
        ),
        title: 'Manga 303',
        isAdult: false,
        requestedByUserId: admin.id,
        status: RequestStatus.available,
        fulfillmentInstanceId: 'inkarr-adult',
        stage: 'available',
      );
      failNextTranslation = true;
      await expectLater(
        () => app.requestService.requestTranslationForExisting(
          actor: admin,
          serverAllowAdult: true,
          requestId: availManga.id,
        ),
        throwsA(isA<UpstreamError>()),
      );
      expect(
        database.requests
            .getMediaRequestById(availManga.id)!
            .options['_translationDispatching'],
        isNull,
      );
      failNextTranslation = false;
      final translated = await app.requestService.requestTranslationForExisting(
        actor: admin,
        serverAllowAdult: true,
        requestId: availManga.id,
      );
      expect(translated['isAdult'], isTrue);
      expect(capturedFulfillmentBodies.last['isAdult'], isTrue);
      expect(
        database.requests
            .getMediaRequestById(availManga.id)!
            .options['translate'],
        isTrue,
      );
      expect(
        database.requests
            .getMediaRequestById(availManga.id)!
            .options['_translationDispatching'],
        isNull,
      );

      // P2-B4: Sonarr existing series preserves existing tags + merges default/request/keigosub.
      final sonarrReq = database.requests.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.tv,
          providerId: 'tmdb',
          externalId: '5555',
        ),
        title: 'Existing Show',
        isAdult: false,
        requestedByUserId: admin.id,
        status: RequestStatus.approved,
        stage: 'approved',
        options: const <String, Object?>{
          'externalIds': <String, Object?>{'tvdbId': 5555},
          'tags': <String>['req-tag'],
          'translate': true,
        },
      );
      await app.requestService.dispatchRequest(
        admin: admin,
        serverAllowAdult: true,
        requestId: sonarrReq.id,
        payload: const <String, Object?>{'targetInstanceId': 'sonarr-main'},
      );
      expect(capturedSonarrPut, isNotNull);
      expect(capturedSonarrPut!['tags'], <int>[1, 2, 4, 3]);

      // P2-B4: ScryerClient.addTagsToTitle deduplicates and skips empty; _dispatchScryer existing branch calls it.
      final scryerClient = ScryerClient(
        baseUrl: 'http://scryer:8080',
        apiKey: 'sc-key',
        httpClient: MockClient((request) async {
          scryerTagMutations += 1;
          final body = jsonDecode(request.body) as Map<String, Object?>;
          final input =
              (body['variables'] as Map<String, Object?>)['input']
                  as Map<String, Object?>;
          capturedScryerTags = (input['add'] as List).cast<String>();
          return http.Response(
            jsonEncode(<String, Object?>{
              'data': <String, Object?>{'updateTitleTags': <Object?>[]},
            }),
            200,
          );
        }),
      );
      await scryerClient.addTagsToTitle(
        titleId: 't1',
        tags: const <String>['  ', ''],
      );
      expect(scryerTagMutations, 0);
      await scryerClient.addTagsToTitle(
        titleId: 't1',
        tags: const <String>['alpha', 'ALPHA', '  beta  '],
      );
      expect(scryerTagMutations, 1);
      expect(capturedScryerTags, <String>['alpha', 'beta']);
      scryerClient.close();

      scryerTagMutations = 0;
      capturedScryerTags = null;
      final scryerReq = database.requests.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.anime,
          providerId: 'anilist',
          externalId: '999',
        ),
        title: 'Existing Anime',
        isAdult: false,
        requestedByUserId: admin.id,
        status: RequestStatus.approved,
        stage: 'approved',
        options: const <String, Object?>{
          'tags': <String>['req-tag'],
          'translate': true,
        },
      );
      await app.requestService.dispatchRequest(
        admin: admin,
        serverAllowAdult: true,
        requestId: scryerReq.id,
        payload: const <String, Object?>{'targetInstanceId': 'scryer-main'},
      );
      expect(scryerTagMutations, 1);
      expect(capturedScryerTags, <String>[
        'default-tag',
        'req-tag',
        'keigosub',
      ]);

      // P2-B5: Radarr uses externalIds.tmdbId when providerId != 'tmdb' (both dispatch and translation).
      final radarrCross = database.requests.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'anilist',
          externalId: '99999',
        ),
        title: 'Cross Provider Movie',
        isAdult: false,
        requestedByUserId: admin.id,
        status: RequestStatus.approved,
        stage: 'approved',
        options: const <String, Object?>{
          'externalIds': <String, Object?>{'tmdbId': 550},
        },
      );
      await app.requestService.dispatchRequest(
        admin: admin,
        serverAllowAdult: true,
        requestId: radarrCross.id,
        payload: const <String, Object?>{'targetInstanceId': 'radarr-main'},
      );
      expect(radarrAddTmdbId, 550);

      final radarrTrans = database.requests.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'anilist',
          externalId: '88888',
        ),
        title: 'Cross Provider Movie',
        isAdult: false,
        requestedByUserId: admin.id,
        status: RequestStatus.available,
        fulfillmentInstanceId: 'radarr-main',
        stage: 'available',
        options: const <String, Object?>{
          'externalIds': <String, Object?>{'tmdbId': 550},
        },
      );
      await app.requestService.requestTranslationForExisting(
        actor: admin,
        serverAllowAdult: true,
        requestId: radarrTrans.id,
      );
      expect(radarrPutPaths, <String>['/api/v3/movie/77']);

      // P2-B8: library_items.is_adult ratchets createRequest and createTranslationRequest.
      database.library.upsertLibraryItem(
        id: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '4040',
        ),
        title: 'Adult Library Film',
        isAdult: true,
      );
      await expectLater(
        () => app.requestService.createRequest(
          requester: sfwUser,
          serverAllowAdult: true,
          payload: const <String, Object?>{
            'mediaType': 'movie',
            'providerId': 'tmdb',
            'externalId': '4040',
            'title': 'Adult Library Film',
            'isAdult': false,
          },
        ),
        throwsA(isA<ForbiddenError>()),
      );
      await expectLater(
        () => app.requestService.createTranslationRequest(
          requester: sfwUser,
          serverAllowAdult: true,
          payload: const <String, Object?>{
            'mediaType': 'movie',
            'providerId': 'tmdb',
            'externalId': '4040',
            'title': 'Adult Library Film',
            'isAdult': false,
          },
        ),
        throwsA(isA<ForbiddenError>()),
      );
    });

    test('concurrent dispatchRequest and requestTranslationForExisting allow only one in-flight claim', () async {
      final database = UniseerrDatabase.inMemory();
      final dispatchEntered = Completer<void>();
      final releaseDispatch = Completer<void>();
      final translateEntered = Completer<void>();
      final releaseTranslate = Completer<void>();
      var postCount = 0;

      final app = UniseerrApp.create(
        config: UniseerrConfig(configDir: tempDir.path, anilistEnabled: false),
        database: database,
        internalHttpClient: MockClient((request) async {
          if (request.url.host == 'inkarr-slow' &&
              request.url.path == '/api/v1/requests' &&
              request.method == 'POST') {
            postCount += 1;
            final body = jsonDecode(request.body) as Map<String, Object?>;
            final opts = body['options'] as Map<String, Object?>? ?? const {};
            if (opts['translateOnly'] == true) {
              if (!translateEntered.isCompleted) {
                translateEntered.complete();
              }
              await releaseTranslate.future;
            } else {
              if (!dispatchEntered.isCompleted) {
                dispatchEntered.complete();
              }
              await releaseDispatch.future;
            }
            return http.Response(
              jsonEncode(<String, Object?>{
                'remoteRequestId': 'slow-$postCount',
                'status': 'submitted',
                'progressPercent': 10,
                'stage': 'queued',
              }),
              201,
            );
          }
          return http.Response('not found', 404);
        }),
      );
      addTearDown(app.close);

      final admin = database.users.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
      );
      database.instances.createInstance(
        id: 'inkarr-slow',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr Slow',
        baseUrl: 'http://inkarr-slow:8080',
        apiKey: 'slow-key',
        mediaTypes: const <MediaType>[MediaType.manga],
        enabled: true,
      );

      final pendingDispatch = database.requests.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'anilist',
          externalId: '701',
        ),
        title: 'Race Manga Dispatch',
        isAdult: false,
        requestedByUserId: admin.id,
        status: RequestStatus.approved,
        stage: 'approved',
      );
      final firstDispatch = app.requestService.dispatchRequest(
        admin: admin,
        serverAllowAdult: false,
        requestId: pendingDispatch.id,
        payload: const <String, Object?>{'targetInstanceId': 'inkarr-slow'},
      );
      await dispatchEntered.future;
      await expectLater(
        () => app.requestService.dispatchRequest(
          admin: admin,
          serverAllowAdult: false,
          requestId: pendingDispatch.id,
          payload: const <String, Object?>{'targetInstanceId': 'inkarr-slow'},
        ),
        throwsA(isA<ConflictError>()),
      );
      releaseDispatch.complete();
      final dispatchResult = await firstDispatch;
      expect(dispatchResult['status'], 'queued');
      expect(postCount, 1);

      final availReq = database.requests.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'anilist',
          externalId: '702',
        ),
        title: 'Race Manga Translate',
        isAdult: false,
        requestedByUserId: admin.id,
        status: RequestStatus.available,
        fulfillmentInstanceId: 'inkarr-slow',
        stage: 'available',
      );
      final firstTranslate = app.requestService.requestTranslationForExisting(
        actor: admin,
        serverAllowAdult: false,
        requestId: availReq.id,
      );
      await translateEntered.future;
      await expectLater(
        () => app.requestService.requestTranslationForExisting(
          actor: admin,
          serverAllowAdult: false,
          requestId: availReq.id,
        ),
        throwsA(isA<ConflictError>()),
      );
      releaseTranslate.complete();
      await firstTranslate;
      expect(postCount, 2);
      expect(
        database.requests
            .getMediaRequestById(availReq.id)!
            .options['translate'],
        isTrue,
      );
      expect(
        database.requests
            .getMediaRequestById(availReq.id)!
            .options['_translationDispatching'],
        isNull,
      );
    });
  });
}
