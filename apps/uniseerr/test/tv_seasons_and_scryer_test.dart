import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr/src/app.dart';
import 'package:uniseerr/src/clients/jellyfin_client.dart';
import 'package:uniseerr/src/clients/scryer_client.dart';
import 'package:uniseerr/src/clients/sonarr_client.dart';
import 'package:uniseerr/src/config/uniseerr_config.dart';
import 'package:uniseerr/src/domain/media_identity.dart';
import 'package:uniseerr/src/storage/uniseerr_database.dart';
import 'package:uniseerr/src/storage/uniseerr_models.dart';

import 'test_support.dart';

Future<shelf.Response> _send(
  UniseerrApp app,
  String method,
  String path, {
  String? apiKey,
  Object? body,
}) async {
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
    tempDir = createPackageTestTempDir('uniseerr_seerr_parity_slice6_');
  });

  test(
    'CatalogSeason and CatalogDetail round-trip seasons and externalIds',
    () {
      final detail = CatalogDetail.fromJson(const <String, Object?>{
        'mediaType': 'tv',
        'providerId': 'tmdb',
        'externalId': '1396',
        'title': 'Example Show',
        'contentRating': 'safe',
        'isAdult': false,
        'externalIds': <String, Object?>{'tmdbId': 1396, 'tvdbId': 81189},
        'seasons': <Map<String, Object?>>[
          <String, Object?>{
            'seasonNumber': 0,
            'name': 'Specials',
            'episodeCount': 2,
            'airDate': '2020-01-01',
          },
          <String, Object?>{
            'seasonNumber': 1,
            'name': 'Season 1',
            'episodeCount': 10,
          },
        ],
      });
      expect(detail.seasons, hasLength(2));
      expect(detail.seasons.first.seasonNumber, 0);
      expect(detail.seasons.first.airDate, '2020-01-01');
      expect(detail.seasons.last.name, 'Season 1');
      expect(detail.seasons.last.episodeCount, 10);
      expect(detail.externalIds['tvdbId'], 81189);
      expect(detail.toJson()['seasons'], hasLength(2));

      final withoutSeasons = CatalogDetail.fromJson(const <String, Object?>{
        'mediaType': 'movie',
        'providerId': 'tmdb',
        'externalId': '42',
        'title': 'Example Movie',
        'contentRating': 'safe',
        'isAdult': false,
      });
      expect(withoutSeasons.seasons, isEmpty);
      expect(withoutSeasons.toJson().containsKey('seasons'), isFalse);
    },
  );

  test('Jellyfin single-sweep season sync links seasons across pages and derives partially_available (ignoring Season 0)', () async {
    final requests = <Uri>[];
    final database = UniseerrDatabase.inMemory();
    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        tmdbApiKey: 'tmdb-key',
        anilistEnabled: false,
      ),
      database: database,
      internalHttpClient: MockClient((request) async {
        requests.add(request.url);
        if (request.url.host == 'jellyfin' && request.url.path == '/Items') {
          expect(
            request.url.queryParameters['IncludeItemTypes'],
            'Movie,Series,Season',
          );
          expect(
            request.url.queryParameters['Fields'],
            'ProviderIds,ParentId,IndexNumber',
          );
          final startIndex = int.parse(
            request.url.queryParameters['StartIndex'] ?? '0',
          );
          if (startIndex == 0) {
            final filler = List<Map<String, Object?>>.generate(
              499,
              (index) => <String, Object?>{
                'Id': 'movie-$index',
                'Name': 'Movie $index',
                'Type': 'Movie',
                'ProviderIds': <String, Object?>{'Tmdb': '${10000 + index}'},
              },
            );
            return http.Response(
              jsonEncode(<String, Object?>{
                'Items': <Map<String, Object?>>[
                  <String, Object?>{
                    'Id': 'series-100',
                    'Name': 'Multi-Season Show',
                    'Type': 'Series',
                    'ProviderIds': <String, Object?>{
                      'Tmdb': '100',
                      'Tvdb': '55100',
                    },
                  },
                  ...filler,
                ],
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode(<String, Object?>{
              'Items': <Map<String, Object?>>[
                <String, Object?>{
                  'Id': 'season-100-1',
                  'Name': 'Season 1',
                  'Type': 'Season',
                  'ParentId': 'series-100',
                  'IndexNumber': 1,
                },
                <String, Object?>{
                  'Id': 'season-100-1-dup',
                  'Name': 'Season 1 Dup',
                  'Type': 'Season',
                  'ParentId': 'series-100',
                  'IndexNumber': 1,
                },
                <String, Object?>{
                  'Id': 'season-100-0',
                  'Name': 'Specials',
                  'Type': 'Season',
                  'ParentId': 'series-100',
                  'IndexNumber': 0,
                },
              ],
            }),
            200,
          );
        }
        return http.Response('[]', 404);
      }),
      metadataHttpClient: MockClient((request) async {
        if (request.url.path == '/3/tv/100') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'id': 100,
              'name': 'Multi-Season Show',
              'adult': false,
              'first_air_date': '2022-01-01',
              'number_of_episodes': 22,
              'external_ids': <String, Object?>{
                'tvdb_id': 55100,
                'imdb_id': 'tt0000100',
              },
              'seasons': <Map<String, Object?>>[
                <String, Object?>{
                  'season_number': 0,
                  'name': 'Specials',
                  'episode_count': 2,
                },
                <String, Object?>{
                  'season_number': 1,
                  'name': 'Season 1',
                  'episode_count': 10,
                },
                <String, Object?>{
                  'season_number': 2,
                  'name': 'Season 2',
                  'episode_count': 10,
                },
              ],
            }),
            200,
          );
        }
        return http.Response('{}', 404);
      }),
    );
    addTearDown(app.close);

    final admin = database.users.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
    );
    final adminKey =
        app.authService.createPersonalApiKey(user: admin, name: 'k')['key']
            as String;
    database.instances.createInstance(
      id: 'jellyfin-1',
      kind: ServiceInstanceKind.jellyfin,
      name: 'Jellyfin',
      baseUrl: 'http://jellyfin:8096',
      publicUrl: 'https://watch.example.com',
      apiKey: 'jf-key',
    );

    final seriesId = CanonicalMediaId(
      mediaType: MediaType.tv,
      providerId: 'tmdb',
      externalId: '100',
    );
    // Seed an unrelated capabilitiesState key to verify merge preserves it.
    database.library.upsertLibraryItem(
      id: seriesId,
      title: 'Multi-Season Show',
      isAdult: false,
      instanceId: 'jellyfin-1',
      capabilitiesState: const <String, Object?>{'lrcMode': 'bilingual'},
    );

    final summary = await app.librarySyncService.syncAll();
    expect(summary['synced'], 500);
    expect(requests.where((u) => u.path == '/Items'), hasLength(2));

    final stored = database.library.getLibraryItem(seriesId)!;
    expect(stored.capabilitiesState['lrcMode'], 'bilingual');
    expect(stored.capabilitiesState['availableSeasons'], const <int>[1]);

    // Active pending request on season 2 marks season 2 pending while series is partially_available.
    database.requests.createMediaRequest(
      mediaId: seriesId,
      title: 'Multi-Season Show',
      isAdult: false,
      requestedByUserId: admin.id,
      status: RequestStatus.pending,
      options: const <String, Object?>{
        'seasons': <int>[2],
      },
    );

    final partialResp = await _send(
      app,
      'GET',
      '/api/v1/discover/tv/tmdb/100',
      apiKey: adminKey,
    );
    expect(partialResp.statusCode, 200);
    final partialJson =
        jsonDecode(await partialResp.readAsString()) as Map<String, Object?>;
    expect(partialJson['availabilityStatus'], 'partially_available');
    expect(partialJson['externalIds'], <String, Object?>{
      'tmdbId': 100,
      'tvdbId': 55100,
      'imdbId': 'tt0000100',
    });
    final partialSeasons = (partialJson['seasons'] as List)
        .cast<Map<String, Object?>>();
    expect(
      partialSeasons.map((s) => (s['seasonNumber'], s['availabilityStatus'])),
      const <(int, String)>[(0, 'none'), (1, 'available'), (2, 'pending')],
    );

    // When all regular seasons (1 and 2) are available, missing Season 0 must NOT make it partial.
    database.library.upsertLibraryItem(
      id: seriesId,
      title: 'Multi-Season Show',
      isAdult: false,
      instanceId: 'jellyfin-1',
      capabilitiesState: const <String, Object?>{
        'availableSeasons': <int>[1, 2],
      },
    );
    final fullResp = await _send(
      app,
      'GET',
      '/api/v1/discover/tv/tmdb/100',
      apiKey: adminKey,
    );
    expect(fullResp.statusCode, 200);
    final fullJson =
        jsonDecode(await fullResp.readAsString()) as Map<String, Object?>;
    expect(fullJson['availabilityStatus'], 'available');

    // Direct JellyfinClient check for parsed parentId / indexNumber.
    final jfClient = JellyfinClient(
      baseUrl: 'http://jellyfin:8096',
      apiKey: 'jf-key',
      httpClient: MockClient((request) async {
        return http.Response(
          jsonEncode(<String, Object?>{
            'Items': <Map<String, Object?>>[
              <String, Object?>{
                'Id': 's-2',
                'Name': 'Season 2',
                'Type': 'Season',
                'ParentId': 'series-100',
                'IndexNumber': 2,
              },
            ],
          }),
          200,
        );
      }),
    );
    addTearDown(jfClient.close);
    final parsed = (await jfClient.listItems()).single;
    expect(parsed.parentId, 'series-100');
    expect(parsed.indexNumber, 2);
  });

  test('TMDB -> Sonarr rejects missing tvdbId, forwards externalIds.tvdbId, and updates existing series with SeasonSearch', () async {
    final sonarrCalls = <(String, String, Map<String, Object?>?)>[];
    var sonarrExisting = false;

    final database = UniseerrDatabase.inMemory()
      ..instances.createInstance(
        id: 'sonarr-1',
        kind: ServiceInstanceKind.sonarr,
        name: 'Sonarr',
        baseUrl: 'http://sonarr:8989',
        apiKey: 's-key',
        defaultRootFolder: '/tv',
        defaultQualityProfileId: 2,
        mediaTypes: const <MediaType>[MediaType.tv],
      );
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path),
      database: database,
      internalHttpClient: MockClient((request) async {
        if (request.url.host == 'sonarr') {
          final body = request.body.isNotEmpty
              ? jsonDecode(request.body) as Map<String, Object?>
              : null;
          sonarrCalls.add((request.method, request.url.path, body));
          if (request.method == 'GET' && request.url.path == '/api/v3/series') {
            if (!sonarrExisting) {
              return http.Response('[]', 200);
            }
            return http.Response(
              jsonEncode(<Map<String, Object?>>[
                <String, Object?>{
                  'id': 42,
                  'tvdbId': 81189,
                  'title': 'Existing Show',
                  'path': '/tv/Existing Show',
                  'qualityProfileId': 2,
                  'monitored': true,
                  'customUntouchedField': 'preserve-me',
                  'seasons': <Map<String, Object?>>[
                    <String, Object?>{'seasonNumber': 1, 'monitored': true},
                    <String, Object?>{'seasonNumber': 2, 'monitored': false},
                    <String, Object?>{'seasonNumber': 3, 'monitored': false},
                  ],
                },
              ]),
              200,
            );
          }
          if (request.method == 'POST' &&
              request.url.path == '/api/v3/series') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'id': 42,
                'tvdbId': body!['tvdbId'],
                'title': body['title'],
                'monitored': true,
                'statistics': <String, Object?>{
                  'episodeFileCount': 0,
                  'episodeCount': 10,
                },
              }),
              201,
            );
          }
          if (request.method == 'PUT' &&
              request.url.path == '/api/v3/series/42') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'id': 42,
                'tvdbId': 81189,
                'title': 'Existing Show',
                'monitored': true,
              }),
              202,
            );
          }
          if (request.method == 'POST' &&
              request.url.path == '/api/v3/command') {
            return http.Response('{"id":101}', 201);
          }
        }
        return http.Response('unexpected', 500);
      }),
    );
    addTearDown(app.close);

    final admin = database.users.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
    );
    final adminKey =
        app.authService.createPersonalApiKey(user: admin, name: 'k')['key']
            as String;

    // 1. TMDB TV request WITHOUT tvdbId MUST fail instead of sending TMDB ID 1396 as tvdbId.
    final missingTvdbResp = await _send(
      app,
      'POST',
      '/api/v1/requests',
      apiKey: adminKey,
      body: const <String, Object?>{
        'mediaType': 'tv',
        'providerId': 'tmdb',
        'externalId': '1396',
        'title': 'No Tvdb Show',
        'isAdult': false,
      },
    );
    expect(missingTvdbResp.statusCode, 201);
    final missingTvdbJson = jsonDecode(
      await missingTvdbResp.readAsString(),
    ) as Map<String, Object?>;
    expect(missingTvdbJson['status'], 'failed');
    expect(missingTvdbJson['error'], contains('tvdbId'));
    expect(missingTvdbJson['error'], contains('tmdb'));
    expect(sonarrCalls, isEmpty);

    // 2. Invalid monitorType / seasons rejected with 400.
    expect(
      (await _send(
        app,
        'POST',
        '/api/v1/requests',
        apiKey: adminKey,
        body: const <String, Object?>{
          'mediaType': 'tv',
          'providerId': 'tmdb',
          'externalId': '1396',
          'title': 'Bad Monitor',
          'isAdult': false,
          'monitorType': 'bogus',
        },
      )).statusCode,
      400,
    );
    expect(
      (await _send(
        app,
        'POST',
        '/api/v1/requests',
        apiKey: adminKey,
        body: const <String, Object?>{
          'mediaType': 'tv',
          'providerId': 'tmdb',
          'externalId': '1396',
          'title': 'Bad Seasons',
          'isAdult': false,
          'seasons': <int>[-1],
        },
      )).statusCode,
      400,
    );

    // 3. New TMDB TV request WITH externalIds.tvdbId creates series with monitoredSeasons + addOptions.monitor.
    final addResp = await _send(
      app,
      'POST',
      '/api/v1/requests',
      apiKey: adminKey,
      body: const <String, Object?>{
        'mediaType': 'tv',
        'providerId': 'tmdb',
        'externalId': '1396',
        'title': 'Example Show',
        'isAdult': false,
        'externalIds': <String, Object?>{'tmdbId': 1396, 'tvdbId': '81189'},
        'monitorType': 'specific_seasons',
        'seasons': <int>[2, 1, 2],
      },
    );
    expect(addResp.statusCode, 201);
    final addJson =
        jsonDecode(await addResp.readAsString()) as Map<String, Object?>;
    expect(addJson['status'], 'queued');
    expect(addJson['seasons'], const <int>[1, 2]);
    expect(addJson['monitorType'], 'specific_seasons');

    final postSeries = sonarrCalls.singleWhere(
      (c) => c.$1 == 'POST' && c.$2 == '/api/v3/series',
    );
    expect(postSeries.$3!['tvdbId'], 81189);
    expect(postSeries.$3!['seasons'], const <Map<String, Object?>>[
      <String, Object?>{'seasonNumber': 1, 'monitored': true},
      <String, Object?>{'seasonNumber': 2, 'monitored': true},
    ]);
    expect(postSeries.$3!['addOptions'], <String, Object?>{
      'monitor': 'none',
      'searchForMissingEpisodes': true,
    });

    // 4. Existing series on Sonarr updates monitored seasons preserving fields and triggers SeasonSearch.
    sonarrCalls.clear();
    sonarrExisting = true;
    final existingResp = await _send(
      app,
      'POST',
      '/api/v1/requests',
      apiKey: adminKey,
      body: const <String, Object?>{
        'mediaType': 'tv',
        'providerId': 'tmdb',
        'externalId': '1397',
        'title': 'Existing Show',
        'isAdult': false,
        'externalIds': <String, Object?>{'tvdbId': 81189},
        'monitorType': 'specific_seasons',
        'seasons': <int>[2, 3],
      },
    );
    expect(existingResp.statusCode, 201);
    final existingJson =
        jsonDecode(await existingResp.readAsString()) as Map<String, Object?>;
    expect(existingJson['status'], 'queued');

    expect(
      sonarrCalls.where((c) => c.$1 == 'POST' && c.$2 == '/api/v3/series'),
      isEmpty,
    );
    final putCall = sonarrCalls.singleWhere(
      (c) => c.$1 == 'PUT' && c.$2 == '/api/v3/series/42',
    );
    expect(putCall.$3!['customUntouchedField'], 'preserve-me');
    expect(putCall.$3!['seasons'], const <Map<String, Object?>>[
      <String, Object?>{'seasonNumber': 1, 'monitored': true},
      <String, Object?>{'seasonNumber': 2, 'monitored': true},
      <String, Object?>{'seasonNumber': 3, 'monitored': true},
    ]);
    final cmdCalls = sonarrCalls
        .where((c) => c.$1 == 'POST' && c.$2 == '/api/v3/command')
        .toList();
    expect(cmdCalls, hasLength(2));
    expect(cmdCalls[0].$3, <String, Object?>{
      'name': 'SeasonSearch',
      'seriesId': 42,
      'seasonNumber': 2,
    });
    expect(cmdCalls[1].$3, <String, Object?>{
      'name': 'SeasonSearch',
      'seriesId': 42,
      'seasonNumber': 3,
    });

    // Direct SonarrClient monitorMode check.
    final sonarrClient = SonarrClient(
      baseUrl: 'http://sonarr:8989',
      apiKey: 's-key',
      httpClient: MockClient((request) async {
        final payload = jsonDecode(request.body) as Map<String, Object?>;
        expect(payload['addOptions'], <String, Object?>{
          'monitor': 'future',
          'searchForMissingEpisodes': true,
        });
        return http.Response(
          '{"id":1,"tvdbId":10,"title":"F","monitored":true}',
          201,
        );
      }),
    );
    addTearDown(sonarrClient.close);
    await sonarrClient.addSeries(
      tvdbId: 10,
      title: 'F',
      rootFolderPath: '/tv',
      qualityProfileId: 1,
      monitorMode: 'future',
    );
  });

  test('Scryer existing-title calls updateTitle + triggerAcquisitionSearch (never queueExistingTitleDownload)', () async {
    final graphqlCalls = <(String, Map<String, Object?>)>[];
    var scryerExisting = false;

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
          final body = jsonDecode(request.body) as Map<String, Object?>;
          final query = body['query'] as String;
          final vars =
              body['variables'] as Map<String, Object?>? ??
              const <String, Object?>{};
          graphqlCalls.add((query, vars));
          expect(query, isNot(contains('queueExistingTitleDownload')));

          if (query.contains('titles(')) {
            return http.Response(
              jsonEncode(<String, Object?>{
                'data': <String, Object?>{
                  'titles': <String, Object?>{
                    'hasMore': false,
                    'totalCount': scryerExisting ? 1 : 0,
                    'items': scryerExisting
                        ? <Map<String, Object?>>[
                            <String, Object?>{
                              'id': 'title-99',
                              'name': 'Existing Anime',
                              'facet': 'ANIME',
                              'monitored': true,
                              'externalIds': <Map<String, Object?>>[
                                <String, Object?>{
                                  'source': 'anilist',
                                  'value': '154587',
                                },
                              ],
                            },
                          ]
                        : const <Map<String, Object?>>[],
                  },
                },
              }),
              200,
            );
          }
          if (query.contains('addTitleAndQueueDownload')) {
            return http.Response(
              jsonEncode(<String, Object?>{
                'data': <String, Object?>{
                  'addTitleAndQueueDownload': <String, Object?>{
                    'title': <String, Object?>{
                      'id': 'title-new',
                      'name': 'New Anime',
                    },
                    'downloadJobId': 'j-1',
                  },
                },
              }),
              200,
            );
          }
          if (query.contains('updateTitle(')) {
            return http.Response(
              jsonEncode(<String, Object?>{
                'data': <String, Object?>{
                  'updateTitle': <String, Object?>{
                    'id': 'title-99',
                    'name': 'Existing Anime',
                    'monitored': true,
                  },
                },
              }),
              200,
            );
          }
          if (query.contains('triggerAcquisitionSearch')) {
            final input = vars['input'] as Map<String, Object?>? ?? const {};
            if (input.containsKey('wantedKind')) {
              return http.Response(
                jsonEncode(<String, Object?>{
                  'errors': <Map<String, Object?>>[
                    <String, Object?>{
                      'message': 'validation: Automatic search selects a title and optional season, without Wanted filters',
                    },
                  ],
                }),
                200,
              );
            }
            return http.Response(
              jsonEncode(<String, Object?>{
                'data': <String, Object?>{
                  'triggerAcquisitionSearch': <String, Object?>{
                    'id': 'acq-1',
                    'state': 'QUEUED',
                  },
                },
              }),
              200,
            );
          }
        }
        return http.Response('unexpected', 500);
      }),
    );
    addTearDown(app.close);

    final admin = database.users.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
    );
    final adminKey =
        app.authService.createPersonalApiKey(user: admin, name: 'k')['key']
            as String;

    // 1. New title maps monitorType 'missing_and_future' -> 'MISSING_AND_FUTURE_EPISODES'.
    final newResp = await _send(
      app,
      'POST',
      '/api/v1/requests',
      apiKey: adminKey,
      body: const <String, Object?>{
        'mediaType': 'anime',
        'providerId': 'anilist',
        'externalId': '99999',
        'title': 'New Anime',
        'isAdult': false,
        'monitorType': 'missing_and_future',
      },
    );
    expect(newResp.statusCode, 201);
    final addCall = graphqlCalls.singleWhere(
      (c) => c.$1.contains('addTitleAndQueueDownload'),
    );
    final addInput = addCall.$2['input'] as Map<String, Object?>;
    expect(addInput['options'], <String, Object?>{
      'monitorType': 'MISSING_AND_FUTURE_EPISODES',
    });

    // 2. Existing title with specific_seasons calls updateTitle + triggerAcquisitionSearch per season.
    graphqlCalls.clear();
    scryerExisting = true;
    final existResp = await _send(
      app,
      'POST',
      '/api/v1/requests',
      apiKey: adminKey,
      body: const <String, Object?>{
        'mediaType': 'anime',
        'providerId': 'anilist',
        'externalId': '154587',
        'title': 'Existing Anime',
        'isAdult': false,
        'monitorType': 'specific_seasons',
        'seasons': <int>[2, 3],
      },
    );
    expect(existResp.statusCode, 201);
    expect(
      graphqlCalls.where((c) => c.$1.contains('addTitleAndQueueDownload')),
      isEmpty,
    );
    final updateCall = graphqlCalls.singleWhere(
      (c) => c.$1.contains('updateTitle('),
    );
    expect(updateCall.$2['input'], <String, Object?>{
      'titleId': 'title-99',
      'options': <String, Object?>{
        'monitorType': 'ADVANCED',
        'monitorSelection': <String, Object?>{
          'seasonNumbers': <int>[2, 3],
        },
      },
    });
    final searchCalls = graphqlCalls
        .where((c) => c.$1.contains('triggerAcquisitionSearch'))
        .toList();
    expect(searchCalls, hasLength(2));
    expect(searchCalls[0].$2['input'], <String, Object?>{
      'intent': 'AUTOMATIC',
      'titleId': 'title-99',
      'seasonNumber': 2,
    });
    expect(searchCalls[1].$2['input'], <String, Object?>{
      'intent': 'AUTOMATIC',
      'titleId': 'title-99',
      'seasonNumber': 3,
    });

    // Direct ScryerClient findTitleByExternalIds check.
    final scryerClient = ScryerClient(
      baseUrl: 'http://scryer:8080',
      apiKey: 'sc-key',
      httpClient: MockClient((request) async {
        return http.Response(
          jsonEncode(<String, Object?>{
            'data': <String, Object?>{
              'titles': <String, Object?>{
                'hasMore': false,
                'totalCount': 1,
                'items': <Map<String, Object?>>[
                  <String, Object?>{
                    'id': 'title-42',
                    'name': 'Match By Tvdb',
                    'facet': 'SERIES',
                    'monitored': true,
                    'externalIds': <Map<String, Object?>>[
                      <String, Object?>{'source': 'tvdb', 'value': '7777'},
                    ],
                  },
                ],
              },
            },
          }),
          200,
        );
      }),
    );
    addTearDown(scryerClient.close);
    final found = await scryerClient.findTitleByExternalIds(
      tvdbId: '7777',
      facet: 'series',
    );
    expect(found?.id, 'title-42');
  });

  test('clears stale unassigned message on failed dispatch and cancel', () async {
    final database = UniseerrDatabase.inMemory();
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path),
      database: database,
      internalHttpClient: MockClient((request) async {
        return http.Response(
          jsonEncode(<String, Object?>{
            'errors': <Map<String, Object?>>[
              <String, Object?>{'message': 'upstream boom'},
            ],
          }),
          200,
        );
      }),
    );
    addTearDown(app.close);

    final admin = database.users.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
    );
    final adminKey =
        app.authService.createPersonalApiKey(user: admin, name: 'k')['key']
            as String;

    // Create two stranded approved requests before adding Scryer.
    final reqFail = await _send(
      app,
      'POST',
      '/api/v1/requests',
      apiKey: adminKey,
      body: const <String, Object?>{
        'mediaType': 'anime',
        'providerId': 'anilist',
        'externalId': '30001',
        'title': 'Stranded Fail Anime',
        'isAdult': false,
      },
    );
    expect(reqFail.statusCode, 201);
    final failId =
        (jsonDecode(await reqFail.readAsString()) as Map<String, Object?>)['id']
            as String;

    final reqCancel = await _send(
      app,
      'POST',
      '/api/v1/requests',
      apiKey: adminKey,
      body: const <String, Object?>{
        'mediaType': 'anime',
        'providerId': 'anilist',
        'externalId': '30002',
        'title': 'Stranded Cancel Anime',
        'isAdult': false,
      },
    );
    expect(reqCancel.statusCode, 201);
    final cancelId =
        (jsonDecode(await reqCancel.readAsString())
                as Map<String, Object?>)['id']
            as String;

    // Now add Scryer and dispatch the first stranded request; upstream fails.
    database.instances.createInstance(
      id: 'scryer-1',
      kind: ServiceInstanceKind.scryer,
      name: 'Scryer',
      baseUrl: 'http://scryer:8080',
      apiKey: 'sc-key',
      mediaTypes: const <MediaType>[MediaType.anime],
    );
    final dispatchResp = await _send(
      app,
      'POST',
      '/api/v1/requests/$failId/dispatch',
      apiKey: adminKey,
      body: const <String, Object?>{},
    );
    expect(dispatchResp.statusCode, 200);
    final failedJson =
        jsonDecode(await dispatchResp.readAsString()) as Map<String, Object?>;
    expect(failedJson['status'], 'failed');
    expect(failedJson['message'], isNull);
    expect(failedJson['error'], contains('upstream boom'));

    // Cancel the second stranded request and confirm stale message is cleared.
    final cancelResp = await _send(
      app,
      'POST',
      '/api/v1/requests/$cancelId/cancel',
      apiKey: adminKey,
      body: const <String, Object?>{},
    );
    expect(cancelResp.statusCode, 200);
    final cancelledJson =
        jsonDecode(await cancelResp.readAsString()) as Map<String, Object?>;
    expect(cancelledJson['status'], 'cancelled');
    expect(cancelledJson['message'], isNull);
  });
}
