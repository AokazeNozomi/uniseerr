import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr/src/app.dart';
import 'package:uniseerr/src/clients/arr_v3_client.dart';
import 'package:uniseerr/src/clients/radarr_client.dart';
import 'package:uniseerr/src/clients/scryer_client.dart';
import 'package:uniseerr/src/config/uniseerr_config.dart';
import 'package:uniseerr/src/domain/media_identity.dart';
import 'package:uniseerr/src/storage/uniseerr_database.dart';
import 'package:uniseerr/src/storage/uniseerr_models.dart';

import 'test_support.dart';

FutureOr<shelf.Response> _send(
  UniseerrApp app,
  String method,
  String path, {
  String? apiKey,
  Object? body,
}) {
  return app.handler(
    shelf.Request(
      method,
      Uri.parse('http://localhost:8080$path'),
      headers: <String, String>{
        'x-api-key': ?apiKey,
        if (body != null) 'content-type': 'application/json',
      },
      body: body != null ? jsonEncode(body) : null,
    ),
  );
}

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = createPackageTestTempDir('uniseerr_seerr_parity_slice5_');
  });

  test('ArrV3Client.getTags returns typed ArrTag records', () async {
    final client = RadarrClient(
      baseUrl: 'http://radarr.internal:7878',
      apiKey: 'radarr-key',
      httpClient: MockClient((request) async {
        expect(request.method, 'GET');
        expect(request.url.path, '/api/v3/tag');
        expect(request.headers['x-api-key'], 'radarr-key');
        return http.Response(
          jsonEncode(<Map<String, Object?>>[
            <String, Object?>{'id': 1, 'label': 'anime'},
            <String, Object?>{'id': 2, 'label': 'keigosub'},
          ]),
          200,
        );
      }),
    );
    addTearDown(client.close);

    final tags = await client.getTags();
    expect(tags, hasLength(2));
    expect(tags.first, isA<ArrTag>());
    expect(tags.first.id, 1);
    expect(tags.first.label, 'anime');
    expect(tags.last.toJson(), <String, Object?>{'id': 2, 'label': 'keigosub'});
  });

  test('ScryerClient queries rootFolders, qualityProfiles, tags, libraries and forwards add options', () async {
    Map<String, Object?>? capturedAddInput;
    final client = ScryerClient(
      baseUrl: 'http://scryer.internal:8080',
      apiKey: 'scryer-token',
      httpClient: MockClient((request) async {
        expect(request.headers['authorization'], 'Bearer scryer-token');
        final payload = jsonDecode(request.body) as Map<String, Object?>;
        final query = payload['query'] as String;
        final variables =
            payload['variables'] as Map<String, Object?>? ??
            const <String, Object?>{};
        if (query.contains('rootFolders(')) {
          expect(variables['facet'], 'ANIME');
          return http.Response(
            jsonEncode(<String, Object?>{
              'data': <String, Object?>{
                'rootFolders': <Map<String, Object?>>[
                  <String, Object?>{'path': '/anime', 'isDefault': true},
                ],
              },
            }),
            200,
          );
        }
        if (query.contains('titleCatalogQualityProfileOptions(')) {
          expect(variables['facet'], 'ANIME');
          return http.Response(
            jsonEncode(<String, Object?>{
              'data': <String, Object?>{
                'titleCatalogQualityProfileOptions': <Map<String, Object?>>[
                  <String, Object?>{'id': 'qp-4k', 'name': '2160p Remux'},
                ],
              },
            }),
            200,
          );
        }
        if (query.contains('titleTagDefinitions')) {
          return http.Response(
            jsonEncode(<String, Object?>{
              'data': <String, Object?>{
                'titleTagDefinitions': <Map<String, Object?>>[
                  <String, Object?>{'id': 'tag-1', 'label': 'keigosub'},
                ],
              },
            }),
            200,
          );
        }
        if (query.contains('libraries(')) {
          expect(variables['facet'], 'ANIME');
          return http.Response(
            jsonEncode(<String, Object?>{
              'data': <String, Object?>{
                'libraries': <Map<String, Object?>>[
                  <String, Object?>{
                    'id': 'lib-anime',
                    'name': 'Anime Library',
                    'facet': 'ANIME',
                    'isDefault': true,
                    'qualityProfileId': 'qp-4k',
                    'defaultMonitorType': 'ALL',
                  },
                ],
              },
            }),
            200,
          );
        }
        if (query.contains('addTitleAndQueueDownload')) {
          capturedAddInput = variables['input'] as Map<String, Object?>;
          return http.Response(
            jsonEncode(<String, Object?>{
              'data': <String, Object?>{
                'addTitleAndQueueDownload': <String, Object?>{
                  'title': <String, Object?>{'id': 'sc-99', 'name': 'Frieren'},
                  'downloadJobId': 'job-99',
                },
              },
            }),
            200,
          );
        }
        return http.Response('{}', 404);
      }),
    );
    addTearDown(client.close);

    final folders = await client.getRootFolders('anime');
    expect(folders.single.path, '/anime');
    expect(folders.single.isDefault, isTrue);

    final profiles = await client.getQualityProfiles(facet: 'anime');
    expect(profiles.single.id, 'qp-4k');
    expect(profiles.single.name, '2160p Remux');

    final tags = await client.getTagDefinitions();
    expect(tags.single.id, 'tag-1');
    expect(tags.single.label, 'keigosub');

    final libraries = await client.getLibraries(facet: 'anime');
    expect(libraries.single.id, 'lib-anime');
    expect(libraries.single.qualityProfileId, 'qp-4k');
    expect(libraries.single.defaultMonitorType, 'ALL');

    await client.addTitleAndQueueDownload(
      name: 'Frieren',
      facet: 'anime',
      anilistId: '154587',
      libraryId: 'lib-anime',
      qualityProfileId: 'qp-4k',
      monitorType: 'SELECT',
      seasonNumbers: const <int>[1, 2],
      tags: const <String>['keigosub', 'requested'],
    );
    expect(capturedAddInput, isNotNull);
    expect(capturedAddInput!['libraryId'], 'lib-anime');
    expect(capturedAddInput!['options'], <String, Object?>{
      'qualityProfileId': 'qp-4k',
      'monitorType': 'SELECT',
      'monitorSelection': <String, Object?>{
        'seasonNumbers': <int>[1, 2],
      },
    });
    expect(capturedAddInput!['tags'], <String>['keigosub', 'requested']);
    expect(capturedAddInput!.containsKey('rootFolderPath'), isFalse);
  });

  test('instance options endpoint, request options redaction, 4K routing isolation, and admin overrides', () async {
    final fixedNow = DateTime.utc(2026, 12, 29, 4, 0);
    final radarrBodies = <Map<String, Object?>>[];
    final radarr4kBodies = <Map<String, Object?>>[];
    final radarrTagCreates = <String>[];
    final sonarrBodies = <Map<String, Object?>>[];
    final scryerInputs = <Map<String, Object?>>[];

    final database = UniseerrDatabase.inMemory();
    final config = UniseerrConfig(
      configDir: tempDir.path,
      allowAdultContent: true,
    );
    final app = UniseerrApp.create(
      config: config,
      database: database,
      clock: () => fixedNow,
      internalHttpClient: MockClient((request) async {
        final host = request.url.host;
        final path = request.url.path;
        if (host == 'radarr-hd' || host == 'radarr-4k') {
          if (path == '/api/v3/rootfolder') {
            return http.Response(
              jsonEncode(<Map<String, Object?>>[
                <String, Object?>{'id': 1, 'path': '/movies/$host'},
              ]),
              200,
            );
          }
          if (path == '/api/v3/qualityprofile') {
            return http.Response(
              jsonEncode(<Map<String, Object?>>[
                <String, Object?>{'id': 1, 'name': 'HD-1080p'},
                <String, Object?>{'id': 5, 'name': 'Ultra-HD'},
              ]),
              200,
            );
          }
          if (path == '/api/v3/tag' && request.method == 'GET') {
            return http.Response(
              jsonEncode(<Map<String, Object?>>[
                <String, Object?>{'id': 10, 'label': 'base'},
              ]),
              200,
            );
          }
          if (path == '/api/v3/tag' && request.method == 'POST') {
            final body = jsonDecode(request.body) as Map<String, Object?>;
            final label = body['label'] as String;
            radarrTagCreates.add(label);
            return http.Response(
              jsonEncode(<String, Object?>{
                'id': 100 + radarrTagCreates.length,
                'label': label,
              }),
              201,
            );
          }
          if (path == '/api/v3/movie' && request.method == 'POST') {
            final body = jsonDecode(request.body) as Map<String, Object?>;
            if (host == 'radarr-hd') {
              radarrBodies.add(body);
            } else {
              radarr4kBodies.add(body);
            }
            return http.Response(
              jsonEncode(<String, Object?>{
                'id': 501,
                'title': body['title'],
                'tmdbId': body['tmdbId'],
                'monitored': true,
                'hasFile': false,
              }),
              201,
            );
          }
        }
        if (host == 'sonarr') {
          if (path == '/api/v3/rootfolder') {
            return http.Response(
              jsonEncode(<Map<String, Object?>>[
                <String, Object?>{'id': 1, 'path': '/tv'},
              ]),
              200,
            );
          }
          if (path == '/api/v3/qualityprofile') {
            return http.Response(
              jsonEncode(<Map<String, Object?>>[
                <String, Object?>{'id': 2, 'name': 'WEB-1080p'},
              ]),
              200,
            );
          }
          if (path == '/api/v3/tag' && request.method == 'GET') {
            return http.Response('[]', 200);
          }
          if (path == '/api/v3/tag' && request.method == 'POST') {
            final body = jsonDecode(request.body) as Map<String, Object?>;
            return http.Response(
              jsonEncode(<String, Object?>{'id': 20, 'label': body['label']}),
              201,
            );
          }
          if (path == '/api/v3/series' && request.method == 'POST') {
            final body = jsonDecode(request.body) as Map<String, Object?>;
            sonarrBodies.add(body);
            return http.Response(
              jsonEncode(<String, Object?>{
                'id': 601,
                'title': body['title'],
                'tvdbId': body['tvdbId'],
                'monitored': true,
                'statistics': <String, Object?>{
                  'episodeFileCount': 0,
                  'episodeCount': 12,
                },
              }),
              201,
            );
          }
        }
        if (host == 'scryer' && path == '/graphql') {
          final payload = jsonDecode(request.body) as Map<String, Object?>;
          final query = payload['query'] as String;
          final variables =
              payload['variables'] as Map<String, Object?>? ??
              const <String, Object?>{};
          if (query.contains('rootFolders(')) {
            return http.Response(
              jsonEncode(<String, Object?>{
                'data': <String, Object?>{
                  'rootFolders': <Map<String, Object?>>[
                    <String, Object?>{'path': '/anime', 'isDefault': true},
                  ],
                },
              }),
              200,
            );
          }
          if (query.contains('titleCatalogQualityProfileOptions(')) {
            return http.Response(
              jsonEncode(<String, Object?>{
                'data': <String, Object?>{
                  'titleCatalogQualityProfileOptions': <Map<String, Object?>>[
                    <String, Object?>{'id': 'sc-qp-1', 'name': 'Anime HD'},
                  ],
                },
              }),
              200,
            );
          }
          if (query.contains('titleTagDefinitions')) {
            return http.Response(
              jsonEncode(<String, Object?>{
                'data': <String, Object?>{
                  'titleTagDefinitions': <Map<String, Object?>>[
                    <String, Object?>{'id': 'st-1', 'label': 'subbed'},
                  ],
                },
              }),
              200,
            );
          }
          if (query.contains('libraries(')) {
            return http.Response(
              jsonEncode(<String, Object?>{
                'data': <String, Object?>{
                  'libraries': <Map<String, Object?>>[
                    <String, Object?>{
                      'id': 'sc-lib-1',
                      'name': 'Anime',
                      'facet': 'ANIME',
                      'isDefault': true,
                    },
                  ],
                },
              }),
              200,
            );
          }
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
          if (query.contains('addTitleAndQueueDownload')) {
            scryerInputs.add(variables['input'] as Map<String, Object?>);
            return http.Response(
              jsonEncode(<String, Object?>{
                'data': <String, Object?>{
                  'addTitleAndQueueDownload': <String, Object?>{
                    'title': <String, Object?>{'id': 'sc-77', 'name': 'Anime'},
                    'downloadJobId': 'job-77',
                  },
                },
              }),
              200,
            );
          }
        }
        return http.Response('{}', 404);
      }),
    );
    addTearDown(app.close);

    final admin = database.users.createUser(
      username: 'admin',
      displayName: 'Admin',
      role: UserRole.admin,
      allowAdult: true,
    );
    final member = database.users.createUser(
      username: 'member',
      displayName: 'Member',
      role: UserRole.user,
      allowAdult: false,
    );
    final adminKey =
        app.authService.createPersonalApiKey(user: admin, name: 'admin')['key']
            as String;
    final memberKey =
        app.authService.createPersonalApiKey(user: member, name: 'm')['key']
            as String;

    // Create instances via admin API storing is4k, defaultTags, Scryer defaults.
    final createRadarrHd = await _send(
      app,
      'POST',
      '/api/v1/instances',
      apiKey: adminKey,
      body: <String, Object?>{
        'id': 'radarr-hd',
        'kind': 'radarr',
        'name': 'Radarr HD',
        'baseUrl': 'http://radarr-hd:7878',
        'apiKey': 'hd-secret',
        'isDefault': true,
        'is4k': false,
        'defaultRootFolder': '/movies/hd-default',
        'defaultQualityProfileId': 1,
        'defaultTags': <String>['Base', 'base'],
      },
    );
    expect(createRadarrHd.statusCode, 201);
    final radarrHdJson =
        jsonDecode(await createRadarrHd.readAsString()) as Map<String, Object?>;
    expect(radarrHdJson['is4k'], isFalse);
    expect(radarrHdJson['defaultTags'], <String>['Base']);

    final createSonarr = await _send(
      app,
      'POST',
      '/api/v1/instances',
      apiKey: adminKey,
      body: <String, Object?>{
        'id': 'sonarr-1',
        'kind': 'sonarr',
        'name': 'Sonarr',
        'baseUrl': 'http://sonarr:8989',
        'apiKey': 'sonarr-secret',
        'mediaTypes': <String>['tv'],
      },
    );
    expect(createSonarr.statusCode, 201);

    final createInkarr = await _send(
      app,
      'POST',
      '/api/v1/instances',
      apiKey: adminKey,
      body: <String, Object?>{
        'id': 'inkarr-1',
        'kind': 'inkarr',
        'name': 'Inkarr',
        'baseUrl': 'http://inkarr:8080',
        'apiKey': 'inkarr-secret',
      },
    );
    expect(createInkarr.statusCode, 201);

    // Invalid defaultTags / is4k types fail with 400.
    expect(
      (await _send(
        app,
        'PATCH',
        '/api/v1/instances/radarr-hd',
        apiKey: adminKey,
        body: <String, Object?>{'is4k': 'yes'},
      )).statusCode,
      400,
    );
    expect(
      (await _send(
        app,
        'PATCH',
        '/api/v1/instances/radarr-hd',
        apiKey: adminKey,
        body: <String, Object?>{'defaultTags': 'not-a-list'},
      )).statusCode,
      400,
    );

    // Admin can fetch options for Radarr and Sonarr; unsupported Inkarr -> 400; non-admin -> 403.
    final radarrOptionsResp = await _send(
      app,
      'GET',
      '/api/v1/instances/radarr-hd/options',
      apiKey: adminKey,
    );
    expect(radarrOptionsResp.statusCode, 200);
    final radarrOptions = jsonDecode(
      await radarrOptionsResp.readAsString(),
    ) as Map<String, Object?>;
    expect(radarrOptions['rootFolders'], hasLength(1));
    expect(radarrOptions['qualityProfiles'], hasLength(2));
    expect(radarrOptions['tags'], hasLength(1));

    expect(
      (await _send(
        app,
        'GET',
        '/api/v1/instances/sonarr-1/options',
        apiKey: adminKey,
      )).statusCode,
      200,
    );
    expect(
      (await _send(
        app,
        'GET',
        '/api/v1/instances/inkarr-1/options',
        apiKey: adminKey,
      )).statusCode,
      400,
    );
    expect(
      (await _send(
        app,
        'GET',
        '/api/v1/instances/radarr-hd/options',
        apiKey: memberKey,
      )).statusCode,
      403,
    );

    // Request options: adult_policy_denied for SFW member.
    final adultOptsResp = await _send(
      app,
      'GET',
      '/api/v1/requests/options?mediaType=movie&isAdult=true',
      apiKey: memberKey,
    );
    expect(adultOptsResp.statusCode, 403);
    expect(
      ((jsonDecode(await adultOptsResp.readAsString())
              as Map<String, Object?>)['error']
          as Map<String, Object?>)['code'],
      'adult_policy_denied',
    );

    // Request options before any 4K instance exists: has4k is false, sensitive fields redacted for member.
    final memberOptsResp = await _send(
      app,
      'GET',
      '/api/v1/requests/options?mediaType=movie&isAdult=false',
      apiKey: memberKey,
    );
    expect(memberOptsResp.statusCode, 200);
    final memberOpts =
        jsonDecode(await memberOptsResp.readAsString()) as Map<String, Object?>;
    expect(memberOpts['has4k'], isFalse);
    final memberItem =
        (memberOpts['items'] as List).single as Map<String, Object?>;
    expect(memberItem['id'], 'radarr-hd');
    expect(memberItem.containsKey('baseUrl'), isFalse);
    expect(memberItem.containsKey('apiKey'), isFalse);
    expect(memberItem.containsKey('webhookSecret'), isFalse);
    expect(memberItem.containsKey('defaultRootFolder'), isFalse);
    expect(memberItem.containsKey('defaultQualityProfileId'), isFalse);
    expect(memberItem.containsKey('defaultTags'), isFalse);

    // Non-admin sending any routing override gets 403.
    for (final override in const <Map<String, Object?>>[
      <String, Object?>{'targetInstanceId': 'radarr-hd'},
      <String, Object?>{'rootFolderPath': '/custom'},
      <String, Object?>{'qualityProfileId': 5},
      <String, Object?>{'libraryId': 'lib-1'},
      <String, Object?>{
        'tags': <String>['vip'],
      },
    ]) {
      final resp = await _send(
        app,
        'POST',
        '/api/v1/requests',
        apiKey: memberKey,
        body: <String, Object?>{
          'mediaType': 'movie',
          'providerId': 'tmdb',
          'externalId': '999',
          'title': 'Override Probe',
          'isAdult': false,
          ...override,
        },
      );
      expect(
        resp.statusCode,
        403,
        reason: 'Expected 403 for non-admin override $override',
      );
    }

    // is4k: true with NO 4K instance stays approved with message (never falls back to radarr-hd).
    final stranded4kResp = await _send(
      app,
      'POST',
      '/api/v1/requests',
      apiKey: adminKey,
      body: <String, Object?>{
        'mediaType': 'movie',
        'providerId': 'tmdb',
        'externalId': '100',
        'title': 'Dune',
        'isAdult': false,
        'is4k': true,
      },
    );
    expect(stranded4kResp.statusCode, 201);
    final stranded4k =
        jsonDecode(await stranded4kResp.readAsString()) as Map<String, Object?>;
    expect(stranded4k['status'], 'approved');
    expect(stranded4k['is4k'], isTrue);
    expect(stranded4k['fulfillmentInstanceId'], isNull);
    expect(
      stranded4k['message'],
      'No enabled matching service instance is configured.',
    );
    expect(radarrBodies, isEmpty);

    // Non-4K request for the same movie coexists independently and forwards admin overrides + merged tags + keigosub.
    final stdResp = await _send(
      app,
      'POST',
      '/api/v1/requests',
      apiKey: adminKey,
      body: <String, Object?>{
        'mediaType': 'movie',
        'providerId': 'tmdb',
        'externalId': '100',
        'title': 'Dune',
        'isAdult': false,
        'is4k': false,
        'translate': true,
        'rootFolderPath': '/movies/override',
        'qualityProfileId': 5,
        'tags': <String>['VIP', 'base'],
      },
    );
    expect(stdResp.statusCode, 201);
    final stdJson =
        jsonDecode(await stdResp.readAsString()) as Map<String, Object?>;
    expect(stdJson['status'], 'queued');
    expect(stdJson['is4k'], isFalse);
    expect(radarrBodies, hasLength(1));
    expect(radarrBodies.single['rootFolderPath'], '/movies/override');
    expect(radarrBodies.single['qualityProfileId'], 5);
    expect(radarrBodies.single['tags'], <int>[10, 101, 102]);
    expect(radarrTagCreates, <String>['VIP', 'keigosub']);

    // Now add a 4K Radarr instance; admin request options show has4k=true and defaults.
    final createRadarr4k = await _send(
      app,
      'POST',
      '/api/v1/instances',
      apiKey: adminKey,
      body: <String, Object?>{
        'id': 'radarr-4k',
        'kind': 'radarr',
        'name': 'Radarr 4K',
        'baseUrl': 'http://radarr-4k:7878',
        'apiKey': '4k-secret',
        'is4k': true,
        'defaultRootFolder': '/movies/4k',
        'defaultQualityProfileId': 5,
        'defaultTags': <String>['4k'],
      },
    );
    expect(createRadarr4k.statusCode, 201);

    final adminOptsResp = await _send(
      app,
      'GET',
      '/api/v1/requests/options?mediaType=movie&isAdult=false',
      apiKey: adminKey,
    );
    final adminOpts =
        jsonDecode(await adminOptsResp.readAsString()) as Map<String, Object?>;
    expect(adminOpts['has4k'], isTrue);
    final adminItems = (adminOpts['items'] as List)
        .cast<Map<String, Object?>>();
    expect(
      adminItems.firstWhere((e) => e['id'] == 'radarr-4k')['defaultRootFolder'],
      '/movies/4k',
    );

    // Non-admin can now request 4K (allowed).
    final member4kResp = await _send(
      app,
      'POST',
      '/api/v1/requests',
      apiKey: memberKey,
      body: <String, Object?>{
        'mediaType': 'movie',
        'providerId': 'tmdb',
        'externalId': '200',
        'title': 'Arrival',
        'isAdult': false,
        'is4k': true,
      },
    );
    expect(member4kResp.statusCode, 201);
    final member4k =
        jsonDecode(await member4kResp.readAsString()) as Map<String, Object?>;

    // Stranded anime request before Scryer exists.
    final strandedAnimeResp = await _send(
      app,
      'POST',
      '/api/v1/requests',
      apiKey: adminKey,
      body: <String, Object?>{
        'mediaType': 'anime',
        'providerId': 'anilist',
        'externalId': '154587',
        'title': 'Frieren',
        'isAdult': false,
        'translate': true,
      },
    );
    expect(strandedAnimeResp.statusCode, 201);
    final strandedAnime = jsonDecode(
      await strandedAnimeResp.readAsString(),
    ) as Map<String, Object?>;
    expect(strandedAnime['status'], 'approved');
    expect(strandedAnime['fulfillmentInstanceId'], isNull);

    // Dispatch before Scryer exists fails with 400 and leaves request approved.
    final noMatchDispatch = await _send(
      app,
      'POST',
      '/api/v1/requests/${strandedAnime['id']}/dispatch',
      apiKey: adminKey,
      body: const <String, Object?>{},
    );
    expect(noMatchDispatch.statusCode, 400);
    expect(
      database.requests
          .getMediaRequestById(int.parse(strandedAnime['id'] as String))!
          .status,
      RequestStatus.approved,
    );

    // Non-admin dispatch returns 403.
    expect(
      (await _send(
        app,
        'POST',
        '/api/v1/requests/${strandedAnime['id']}/dispatch',
        apiKey: memberKey,
        body: const <String, Object?>{},
      )).statusCode,
      403,
    );

    // Add Scryer with default library/profile/tags and verify /options works.
    final createScryer = await _send(
      app,
      'POST',
      '/api/v1/instances',
      apiKey: adminKey,
      body: <String, Object?>{
        'id': 'scryer-1',
        'kind': 'scryer',
        'name': 'Scryer Anime',
        'baseUrl': 'http://scryer:8080',
        'apiKey': 'scryer-secret',
        'mediaTypes': <String>['movie', 'tv', 'anime'],
        'defaultScryerQualityProfileId': 'sc-qp-1',
        'defaultScryerLibraryId': 'sc-lib-1',
        'defaultTags': <String>['auto'],
      },
    );
    expect(createScryer.statusCode, 201);
    final scryerOptsResp = await _send(
      app,
      'GET',
      '/api/v1/instances/scryer-1/options',
      apiKey: adminKey,
    );
    expect(scryerOptsResp.statusCode, 200);
    final scryerOpts =
        jsonDecode(await scryerOptsResp.readAsString()) as Map<String, Object?>;
    expect(scryerOpts['libraries'], hasLength(1));

    // Dispatch stranded anime request now succeeds and clears stale message.
    final dispatchAnimeResp = await _send(
      app,
      'POST',
      '/api/v1/requests/${strandedAnime['id']}/dispatch',
      apiKey: adminKey,
      body: <String, Object?>{
        'tags': <String>['priority'],
      },
    );
    expect(dispatchAnimeResp.statusCode, 200);
    final dispatchedAnime = jsonDecode(
      await dispatchAnimeResp.readAsString(),
    ) as Map<String, Object?>;
    expect(dispatchedAnime['status'], 'queued');
    expect(dispatchedAnime['fulfillmentInstanceId'], 'scryer-1');
    expect(dispatchedAnime['message'], 'Queued in Scryer Anime.');
    expect(scryerInputs.single['libraryId'], 'sc-lib-1');
    expect(scryerInputs.single['options'], <String, Object?>{
      'qualityProfileId': 'sc-qp-1',
    });
    expect(scryerInputs.single['tags'], <String>[
      'auto',
      'priority',
      'keigosub',
    ]);

    // Dispatching an already assigned/queued request returns 409.
    expect(
      (await _send(
        app,
        'POST',
        '/api/v1/requests/${strandedAnime['id']}/dispatch',
        apiKey: adminKey,
        body: const <String, Object?>{},
      )).statusCode,
      409,
    );

    // Dispatching a pending request returns 409.
    expect(
      (await _send(
        app,
        'POST',
        '/api/v1/requests/${member4k['id']}/dispatch',
        apiKey: adminKey,
        body: const <String, Object?>{},
      )).statusCode,
      409,
    );

    // Dispatch stranded 4K movie to radarr-4k.
    final dispatch4kResp = await _send(
      app,
      'POST',
      '/api/v1/requests/${stranded4k['id']}/dispatch',
      apiKey: adminKey,
      body: const <String, Object?>{},
    );
    expect(dispatch4kResp.statusCode, 200);
    expect(radarr4kBodies, hasLength(1));
    expect(radarr4kBodies.single['rootFolderPath'], '/movies/4k');
    expect(radarr4kBodies.single['qualityProfileId'], 5);

    // Spoofed reserved keys in payload.options are ignored.
    final spoofResp = await _send(
      app,
      'POST',
      '/api/v1/requests',
      apiKey: adminKey,
      body: <String, Object?>{
        'mediaType': 'movie',
        'providerId': 'tmdb',
        'externalId': '300',
        'title': 'Spoof Test',
        'isAdult': false,
        'options': <String, Object?>{
          'is4k': true,
          'rootFolderPath': '/evil',
          'qualityProfileId': 999,
          'libraryId': 'evil-lib',
          'tags': <String>['evil'],
        },
      },
    );
    expect(spoofResp.statusCode, 201);
    final spoofJson =
        jsonDecode(await spoofResp.readAsString()) as Map<String, Object?>;
    final spoofRecord = database.requests.getMediaRequestById(
      int.parse(spoofJson['id'] as String),
    )!;
    expect(spoofRecord.options['is4k'], isFalse);
    expect(spoofRecord.options['rootFolderPath'], isNull);
    expect(spoofRecord.options['qualityProfileId'], isNull);
    expect(spoofRecord.options['libraryId'], isNull);
    expect(spoofRecord.options['tags'], isNull);
    expect(
      spoofRecord.mediaId,
      CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '300',
      ),
    );
  });
}
