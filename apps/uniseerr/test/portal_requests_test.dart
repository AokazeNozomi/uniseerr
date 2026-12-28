import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr/uniseerr.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';

Future<void> main() async {
  late Directory tempDir;

  setUp(() {
    tempDir = createPackageTestTempDir('uniseerr_requests_test_');
  });

  test('Request dispatch routes to Radarr/Sonarr/Scryer/Inkarr/Phonarr with quotas', () async {
    final fixedNow = DateTime.utc(2026, 12, 23, 21, 0);
    late final UniseerrApp app;
    final capturedCalls = <String>[];
    final mockInternal = MockClient((request) async {
      capturedCalls.add(
        '${request.method} ${request.url.host}${request.url.path}',
      );
      final host = request.url.host;
      final path = request.url.path;

      if (host == 'radarr') {
        if (path == '/api/v3/rootfolder') {
          return http.Response(
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{'id': 1, 'path': '/movies'},
            ]),
            200,
          );
        }
        if (path == '/api/v3/qualityprofile') {
          return http.Response(
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{'id': 1, 'name': 'HD'},
            ]),
            200,
          );
        }
        if (path == '/api/v3/movie' && request.method == 'POST') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'id': 42,
              'title': 'Dune',
              'tmdbId': 438631,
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
              <String, Object?>{'id': 2, 'name': 'HD'},
            ]),
            200,
          );
        }
        if (path == '/api/v3/series' && request.method == 'POST') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'id': 99,
              'title': 'Frieren',
              'tvdbId': 424536,
              'monitored': true,
              'statistics': <String, Object?>{
                'episodeFileCount': 0,
                'episodeCount': 28,
              },
            }),
            201,
          );
        }
      }
      if (host == 'scryer' && path == '/health') {
        return http.Response('OK', 200);
      }
      if (host == 'scryer' && path == '/graphql') {
        return http.Response(
          jsonEncode(<String, Object?>{
            'data': <String, Object?>{
              'addTitleAndQueueDownload': <String, Object?>{
                'title': <String, Object?>{
                  'id': 'scryer-1',
                  'name': 'Mob Psycho',
                },
                'downloadJobId': 'job-1',
              },
            },
          }),
          200,
        );
      }
      if ((host == 'inkarr' || host == 'phonarr') &&
          path.endsWith('/providers/${testStore.key}/session')) {
        return http.Response('', 204);
      }
      if ((host == 'inkarr' || host == 'phonarr') &&
          path == '/api/v1/requests') {
        // A worker can start before its queued response reaches the portal.
        if (host == 'inkarr') {
          final payload = jsonDecode(request.body) as Map<String, dynamic>;
          final body = utf8.encode(
            jsonEncode(<String, Object?>{
              'instanceId': 'inkarr-1',
              'remoteRequestId': 'inkarr-job-1',
              'uniseerrRequestId': payload['uniseerrRequestId'],
              'status': 'downloading',
              'progressPercent': 15.0,
              'stage': 'downloading',
              'isAdult': false,
            }),
          );
          final ts = '${fixedNow.millisecondsSinceEpoch ~/ 1000}';
          final callback = await app.handler(
            shelf.Request(
              'POST',
              Uri.parse(
                'http://localhost:8080/api/v1/webhooks/fulfillment/inkarr-1',
              ),
              headers: <String, String>{
                'content-type': 'application/json',
                'x-webhook-timestamp': ts,
                'x-webhook-signature': HmacWebhookSigner.sign(
                  secret: 'test-hook',
                  timestamp: ts,
                  body: body,
                ),
              },
              body: body,
            ),
          );
          expect(callback.statusCode, 200);
        }
        return http.Response(
          jsonEncode(<String, Object?>{
            'remoteRequestId': '$host-job-1',
            'status': 'queued',
            'progressPercent': 5.0,
            'stage': 'queued',
          }),
          201,
        );
      }
      if (host == 'phonarr' && path == '/api/v1/library/RJ123456/extras/file') {
        return http.Response.bytes(validPngBytes, 200);
      }
      if (host == 'phonarr' && path == '/api/v1/library/RJ123456/extras') {
        return http.Response(
          jsonEncode(<String, Object?>{
            'items': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'art.png',
                'title': 'Cover Art',
                'kind': 'image',
                'mimeType': 'image/png',
              },
            ],
          }),
          200,
        );
      }
      return http.Response('unexpected $host $path', 500);
    });

    final database = UniseerrDatabase.inMemory();
    app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path),
      database: database,
      internalHttpClient: mockInternal,
      clock: () => fixedNow,
    );
    addTearDown(app.close);

    final admin = database.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
      allowAdult: false,
    );
    final user = database.createUser(
      username: 'member',
      displayName: 'Member',
      role: UserRole.user,
      quotaLimit: 1,
      autoApprove: false,
    );
    final adminKey =
        app.authService.createPersonalApiKey(user: admin, name: 'a')['key']
            as String;
    final userKey =
        app.authService.createPersonalApiKey(user: user, name: 'u')['key']
            as String;

    database
      ..createInstance(
        id: 'radarr-1',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr',
        baseUrl: 'http://radarr:7878',
        apiKey: 'r-key',
      )
      ..createInstance(
        id: 'sonarr-1',
        kind: ServiceInstanceKind.sonarr,
        name: 'Sonarr',
        baseUrl: 'http://sonarr:8989',
        apiKey: 's-key',
      )
      ..createInstance(
        id: 'scryer-1',
        kind: ServiceInstanceKind.scryer,
        name: 'Scryer',
        baseUrl: 'http://scryer:8080',
        apiKey: 'sc-key',
      )
      ..createInstance(
        id: 'inkarr-1',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr',
        baseUrl: 'http://inkarr:8081',
        apiKey: 'i-key',
        webhookSecret: 'test-hook',
      )
      ..createInstance(
        id: 'phonarr-1',
        kind: ServiceInstanceKind.phonarr,
        name: 'Phonarr',
        baseUrl: 'http://phonarr:8082',
        apiKey: 'p-key',
      );

    final healthResponse = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/instances/scryer-1/test'),
        headers: <String, String>{
          'x-api-key': adminKey,
          'content-type': 'application/json',
        },
        body: '{}',
      ),
    );
    expect(healthResponse.statusCode, 200);
    expect(
      await healthResponse.readAsString(),
      contains('Scryer health check passed. API key not verified.'),
    );
    expect(capturedCalls, isNot(contains('POST scryer/graphql')));

    // 1. Member quota enforcement: 1st request allowed (pending), 2nd returns 429!
    final firstUserReq = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/requests'),
        headers: <String, String>{
          'x-api-key': userKey,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{
          'mediaType': 'movie',
          'providerId': 'tmdb',
          'externalId': '438631',
          'title': 'Dune',
          'isAdult': false,
        }),
      ),
    );
    expect(firstUserReq.statusCode, 201);
    final firstJson =
        jsonDecode(await firstUserReq.readAsString()) as Map<String, Object?>;
    expect(firstJson['status'], 'pending');

    final secondUserReq = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/requests'),
        headers: <String, String>{
          'x-api-key': userKey,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{
          'mediaType': 'movie',
          'providerId': 'tmdb',
          'externalId': '693134',
          'title': 'Dune Part Two',
          'isAdult': false,
        }),
      ),
    );
    expect(secondUserReq.statusCode, 429);

    // 3. Admin approves -> dispatches to Radarr!
    final approve = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8080/api/v1/requests/${firstJson['id']}/approve',
        ),
        headers: <String, String>{
          'x-api-key': adminKey,
          'content-type': 'application/json',
        },
        body: '{}',
      ),
    );
    expect(approve.statusCode, 200);
    expect(capturedCalls, contains('POST radarr/api/v3/movie'));

    // 4. Admin dispatches TV (Sonarr), Anime (Scryer), Manga (Inkarr), Audio (Phonarr).
    for (final reqBody in <Map<String, Object?>>[
      <String, Object?>{
        'mediaType': 'tv',
        'providerId': 'tvdb',
        'externalId': '424536',
        'title': 'Frieren',
        'isAdult': false,
      },
      <String, Object?>{
        'mediaType': 'anime',
        'providerId': 'anilist',
        'externalId': '21507',
        'title': 'Mob Psycho',
        'isAdult': false,
      },
      <String, Object?>{
        'mediaType': 'manga',
        'providerId': testStore.key,
        'externalId': 'RJ123456',
        'title': 'Sample Manga',
        'isAdult': false,
      },
      <String, Object?>{
        'mediaType': 'audio',
        'providerId': testStore.key,
        'externalId': 'RJ123456',
        'title': 'Sample Audio',
        'isAdult': false,
      },
    ]) {
      final response = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8080/api/v1/requests'),
          headers: <String, String>{
            'x-api-key': adminKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(reqBody),
        ),
      );
      expect(response.statusCode, 201);
      if (reqBody['mediaType'] == 'manga') {
        final result =
            jsonDecode(await response.readAsString()) as Map<String, dynamic>;
        expect(result['status'], 'downloading');
        expect(result['progressPercent'], 15.0);
      }
    }
    expect(capturedCalls, contains('POST sonarr/api/v3/series'));
    expect(capturedCalls, contains('POST scryer/graphql'));
    expect(capturedCalls, contains('POST inkarr/api/v1/requests'));
    expect(capturedCalls, contains('POST phonarr/api/v1/requests'));

    // 5. Extras file proxy preserves sandbox CSP & nosniff.
    database.upsertLibraryItem(
      id: CanonicalMediaId(
        mediaType: MediaType.audio,
        providerId: testStore.key,
        externalId: 'RJ123456',
      ),
      title: 'Sample Audio',
      isAdult: false,
      instanceId: 'phonarr-1',
    );
    final extraFile = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8080/api/v1/library/audio/${testStore.key}/RJ123456/extras/file?id=art.png',
        ),
        headers: <String, String>{'x-api-key': userKey},
      ),
    );
    expect(extraFile.statusCode, 200);
    expect(
      extraFile.headers['content-security-policy'],
      "default-src 'none'; sandbox",
    );
    expect(extraFile.headers['x-content-type-options'], 'nosniff');
    expect(extraFile.headers['content-type'], 'image/png');
  });

  test('approveRequest and DiscoverService enforce local adult ratcheting', () async {
    final notifiedUrls = <String>[];
    final mockInternal = MockClient((request) async {
      final host = request.url.host;
      final path = request.url.path;
      if (host == 'radarr-sfw' || host == 'radarr-adult') {
        if (path == '/api/v3/rootfolder') {
          return http.Response(
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{'id': 1, 'path': '/movies'},
            ]),
            200,
          );
        }
        if (path == '/api/v3/qualityprofile') {
          return http.Response(
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{'id': 1, 'name': 'HD'},
            ]),
            200,
          );
        }
        if (path == '/api/v3/movie' && request.method == 'POST') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'id': host == 'radarr-adult' ? 202 : 101,
              'title': 'Movie',
              'tmdbId': 601,
              'monitored': true,
              'hasFile': false,
            }),
            201,
          );
        }
      }
      return http.Response('unexpected $host $path', 500);
    });
    final mockNotify = MockClient((request) async {
      notifiedUrls.add(request.url.toString());
      return http.Response('ok', 200);
    });
    final mockTmdb = MockClient((request) async {
      final path = request.url.path;
      if (path.startsWith('/3/movie/')) {
        final movieId = int.parse(path.split('/').last);
        return http.Response(
          jsonEncode(<String, Object?>{
            'id': movieId,
            'title': 'Upstream SFW Title $movieId',
            'adult': false,
            'poster_path': '/poster_$movieId.jpg',
          }),
          200,
        );
      }
      return http.Response(
        jsonEncode(<String, Object?>{
          'results': <Map<String, Object?>>[
            <String, Object?>{
              'id': 701,
              'media_type': 'movie',
              'title': 'Lib Adult Discovery',
              'adult': false,
              'poster_path': '/701.jpg',
            },
            <String, Object?>{
              'id': 702,
              'media_type': 'movie',
              'title': 'Req Adult Discovery',
              'adult': false,
              'poster_path': '/702.jpg',
            },
            <String, Object?>{
              'id': 703,
              'media_type': 'movie',
              'title': 'Cover Adult Discovery',
              'adult': false,
              'poster_path': '/703.jpg',
            },
            <String, Object?>{
              'id': 704,
              'media_type': 'movie',
              'title': 'Clean SFW Discovery',
              'adult': false,
              'poster_path': '/704.jpg',
            },
          ],
        }),
        200,
      );
    });

    final database = UniseerrDatabase.inMemory()
      ..setSetting('allowAdultContent', 'true')
      ..setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw')
      ..setSetting('adultWebhookUrl', 'https://hooks.example.com/adult');
    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        allowAdultContent: true,
        anilistEnabled: false,
      ),
      database: database,
      internalHttpClient: mockInternal,
      notificationHttpClient: mockNotify,
      tmdbClient: TmdbClient(apiKey: 'tmdb-key', httpClient: mockTmdb),
    );
    addTearDown(app.close);

    final adminAdult = database.createInitialAdmin(
      username: 'admin-adult',
      displayName: 'Adult Admin',
      allowAdult: true,
    );
    final adminSfw = database.createUser(
      username: 'admin-sfw',
      displayName: 'SFW Admin',
      role: UserRole.admin,
      allowAdult: false,
    );
    final memberSfw = database.createUser(
      username: 'member-sfw',
      displayName: 'SFW Member',
      role: UserRole.user,
      allowAdult: false,
    );
    final adminAdultKey =
        app.authService.createPersonalApiKey(
              user: adminAdult,
              name: 'adult',
            )['key']
            as String;
    final memberSfwKey =
        app.authService.createPersonalApiKey(
              user: memberSfw,
              name: 'sfw',
            )['key']
            as String;

    database
      ..createInstance(
        id: 'radarr-sfw',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr SFW',
        baseUrl: 'http://radarr-sfw:7878',
        apiKey: 'r-sfw',
        mediaTypes: const <MediaType>[MediaType.movie],
        isAdult: false,
      )
      ..createInstance(
        id: 'radarr-adult',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr Adult',
        baseUrl: 'http://radarr-adult:7878',
        apiKey: 'r-adult',
        mediaTypes: const <MediaType>[MediaType.movie],
        isAdult: true,
      );

    // R3-M2: Pending SFW requests whose canonical media later becomes adult via
    // library_items, coverStore, or another adult request.
    final sources = <String, CanonicalMediaId>{
      'library': CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '601',
      ),
      'cover': CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '602',
      ),
      'request': CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '603',
      ),
    };
    final pendingBySource = <String, MediaRequestRecord>{
      for (final entry in sources.entries)
        entry.key: database.createMediaRequest(
          mediaId: entry.value,
          title: 'Pending ${entry.key}',
          isAdult: false,
          requestedByUserId: memberSfw.id,
          status: RequestStatus.pending,
        ),
    };

    database.upsertLibraryItem(
      id: sources['library']!,
      title: 'Adult Library Entry',
      isAdult: true,
    );
    app.coverStore.registerCover(
      mediaId: sources['cover']!,
      isAdult: true,
      remoteUrl: 'https://image.tmdb.org/t/p/w500/602.jpg',
    );
    database.createMediaRequest(
      mediaId: sources['request']!,
      title: 'Sibling Adult Request',
      isAdult: true,
      status: RequestStatus.denied,
    );

    for (final entry in pendingBySource.entries) {
      await expectLater(
        () => app.requestService.approveRequest(
          admin: adminSfw,
          serverAllowAdult: true,
          requestId: entry.value.id,
        ),
        throwsA(isA<ForbiddenError>()),
        reason: 'SFW admin must not approve ${entry.key}-ratcheted request',
      );
      final afterDenied = database.getMediaRequestById(entry.value.id)!;
      expect(afterDenied.isAdult, isTrue);
      expect(afterDenied.status, RequestStatus.pending);

      notifiedUrls.clear();
      final approved = await app.requestService.approveRequest(
        admin: adminAdult,
        serverAllowAdult: true,
        requestId: entry.value.id,
      );
      expect(approved['isAdult'], isTrue);
      expect(approved['fulfillmentInstanceId'], 'radarr-adult');
      expect(notifiedUrls, const <String>['https://hooks.example.com/adult']);
    }

    // R3-L1: GET /api/v1/discover/<type>/<provider>/<id> returns 403 to SFW users
    // when locally marked adult (library_items, media_requests, or coverStore),
    // and returns isAdult: true to adult users even when upstream reports adult: false.
    final discoverLibAdultId = CanonicalMediaId(
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      externalId: '701',
    );
    final discoverReqAdultId = CanonicalMediaId(
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      externalId: '702',
    );
    final discoverCoverAdultId = CanonicalMediaId(
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      externalId: '703',
    );
    database
      ..upsertLibraryItem(
        id: discoverLibAdultId,
        title: 'Lib Adult',
        isAdult: true,
      )
      ..createMediaRequest(
        mediaId: discoverReqAdultId,
        title: 'Req Adult',
        isAdult: true,
        status: RequestStatus.denied,
      );
    app.coverStore.registerCover(
      mediaId: discoverCoverAdultId,
      isAdult: true,
      remoteUrl: 'https://image.tmdb.org/t/p/w500/703.jpg',
    );

    for (final externalId in const <String>['701', '702', '703']) {
      final sfwDetail = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'http://localhost:8080/api/v1/discover/movie/tmdb/$externalId',
          ),
          headers: <String, String>{'x-api-key': memberSfwKey},
        ),
      );
      expect(
        sfwDetail.statusCode,
        403,
        reason: 'SFW user must get 403 on locally adult item $externalId',
      );

      final adultDetail = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'http://localhost:8080/api/v1/discover/movie/tmdb/$externalId',
          ),
          headers: <String, String>{'x-api-key': adminAdultKey},
        ),
      );
      expect(adultDetail.statusCode, 200);
      final adultJson =
          jsonDecode(await adultDetail.readAsString()) as Map<String, Object?>;
      expect(adultJson['isAdult'], isTrue);
    }

    // Discover, Search, and Browse also filter locally ratcheted items for SFW users.
    final sfwDiscoverResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8080/api/v1/discover?mediaType=movie'),
        headers: <String, String>{'x-api-key': memberSfwKey},
      ),
    );
    expect(sfwDiscoverResp.statusCode, 200);
    final sfwDiscoverItems =
        (jsonDecode(await sfwDiscoverResp.readAsString())
                as Map<String, Object?>)['items']
            as List;
    expect(
      sfwDiscoverItems.map((entry) => (entry as Map)['externalId']),
      const <String>['704'],
    );

    final sfwSearchResp = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8080/api/v1/search?query=Discovery'),
        headers: <String, String>{'x-api-key': memberSfwKey},
      ),
    );
    expect(sfwSearchResp.statusCode, 200);
    final sfwSearchItems =
        (jsonDecode(await sfwSearchResp.readAsString())
                as Map<String, Object?>)['items']
            as List;
    expect(
      sfwSearchItems.map((entry) => (entry as Map)['externalId']),
      const <String>['704'],
    );
  });

  test('cancelRequest ownership order, deleteRule adult policy, and canonical coverUrl adult detection', () async {
    final now = DateTime.utc(2026, 12, 23, 22, 0);
    final database = UniseerrDatabase.inMemory()
      ..setSetting('allowAdultContent', 'true');
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, allowAdultContent: true),
      database: database,
      clock: () => now,
    );
    addTearDown(app.close);

    final adminAdult = database.createInitialAdmin(
      username: 'admin-adult',
      displayName: 'Admin Adult',
      allowAdult: true,
    );
    final adminSfw = database.createUser(
      username: 'admin-sfw',
      displayName: 'Admin SFW',
      role: UserRole.admin,
      allowAdult: false,
    );
    final memberAdult = database.createUser(
      username: 'member-adult',
      displayName: 'Member Adult',
      role: UserRole.user,
      allowAdult: true,
      quotaLimit: 20,
    );
    final memberSfw = database.createUser(
      username: 'member-sfw',
      displayName: 'Member SFW',
      role: UserRole.user,
      allowAdult: false,
      quotaLimit: 20,
    );

    final adminAdultKey =
        app.authService.createPersonalApiKey(
              user: adminAdult,
              name: 'aa',
            )['key']
            as String;
    final adminSfwKey =
        app.authService.createPersonalApiKey(user: adminSfw, name: 'as')['key']
            as String;
    final memberAdultKey =
        app.authService.createPersonalApiKey(
              user: memberAdult,
              name: 'ma',
            )['key']
            as String;
    final memberSfwKey =
        app.authService.createPersonalApiKey(user: memberSfw, name: 'ms')['key']
            as String;

    // R5-L1: Regular SFW user cancelling another user's request gets uniform 403 'forbidden'
    // for both SFW and adult-resolving requests, without triggering ratchetRequestAdult.
    final r5l1AdultMedia = CanonicalMediaId(
      mediaType: MediaType.manga,
      providerId: testStore.key,
      externalId: 'RJ910001',
    );
    final otherAdultReq = database.createMediaRequest(
      mediaId: r5l1AdultMedia,
      title: 'Other User Locally Adult Request',
      isAdult: false,
      requestedByUserId: memberAdult.id,
      status: RequestStatus.pending,
    );
    app.coverStore.registerCover(
      mediaId: r5l1AdultMedia,
      isAdult: true,
      remoteUrl: 'https://$testCoverHost/rj910001.jpg',
    );
    final otherSfwReq = database.createMediaRequest(
      mediaId: CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '910002',
      ),
      title: 'Other User SFW Request',
      isAdult: false,
      requestedByUserId: memberAdult.id,
      status: RequestStatus.pending,
    );

    final cancelOtherAdult = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8080/api/v1/requests/${otherAdultReq.id}/cancel',
        ),
        headers: <String, String>{
          'x-api-key': memberSfwKey,
          'content-type': 'application/json',
        },
        body: '{}',
      ),
    );
    final cancelOtherSfw = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8080/api/v1/requests/${otherSfwReq.id}/cancel',
        ),
        headers: <String, String>{
          'x-api-key': memberSfwKey,
          'content-type': 'application/json',
        },
        body: '{}',
      ),
    );
    expect(cancelOtherAdult.statusCode, 403);
    expect(cancelOtherSfw.statusCode, 403);
    final cancelOtherAdultCode =
        ((jsonDecode(await cancelOtherAdult.readAsString())
                    as Map<String, Object?>)['error']
                as Map<String, Object?>)['code']
            as String?;
    final cancelOtherSfwCode =
        ((jsonDecode(await cancelOtherSfw.readAsString())
                    as Map<String, Object?>)['error']
                as Map<String, Object?>)['code']
            as String?;
    expect(cancelOtherAdultCode, 'forbidden');
    expect(cancelOtherSfwCode, 'forbidden');
    expect(cancelOtherAdultCode, cancelOtherSfwCode);
    expect(database.getMediaRequestById(otherAdultReq.id)!.isAdult, isFalse);

    // R5-L2: DELETE /api/v1/watch-rules/<id> checks ownership first for non-admins
    // (uniform 403 'forbidden'), then enforces AdultPolicy for owners/admins.
    final adultRule = database.createWatchRule(
      userId: memberAdult.id,
      name: 'Adult Rule',
      mediaType: MediaType.manga,
      providerId: testStore.key,
      query: 'test',
      isAdult: true,
      now: now,
    );
    final sfwRule = database.createWatchRule(
      userId: memberAdult.id,
      name: 'SFW Rule',
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      query: 'dune',
      isAdult: false,
      now: now,
    );

    final nonOwnerDeleteAdult = await app.handler(
      shelf.Request(
        'DELETE',
        Uri.parse('http://localhost:8080/api/v1/watch-rules/${adultRule.id}'),
        headers: <String, String>{'x-api-key': memberSfwKey},
      ),
    );
    final nonOwnerDeleteSfw = await app.handler(
      shelf.Request(
        'DELETE',
        Uri.parse('http://localhost:8080/api/v1/watch-rules/${sfwRule.id}'),
        headers: <String, String>{'x-api-key': memberSfwKey},
      ),
    );
    expect(nonOwnerDeleteAdult.statusCode, 403);
    expect(nonOwnerDeleteSfw.statusCode, 403);
    expect(
      ((jsonDecode(await nonOwnerDeleteAdult.readAsString())
              as Map<String, Object?>)['error']
          as Map<String, Object?>)['code'],
      'forbidden',
    );
    expect(
      ((jsonDecode(await nonOwnerDeleteSfw.readAsString())
              as Map<String, Object?>)['error']
          as Map<String, Object?>)['code'],
      'forbidden',
    );

    final sfwAdminDeleteAdult = await app.handler(
      shelf.Request(
        'DELETE',
        Uri.parse('http://localhost:8080/api/v1/watch-rules/${adultRule.id}'),
        headers: <String, String>{'x-api-key': adminSfwKey},
      ),
    );
    expect(sfwAdminDeleteAdult.statusCode, 403);
    expect(
      ((jsonDecode(await sfwAdminDeleteAdult.readAsString())
              as Map<String, Object?>)['error']
          as Map<String, Object?>)['code'],
      'adult_policy_denied',
    );
    expect(database.getWatchRuleById(adultRule.id), isNotNull);

    // Owner whose adult access was revoked also receives 403 on DELETE.
    database.updateUser(memberAdult.id, allowAdult: false);
    final revokedOwnerDelete = await app.handler(
      shelf.Request(
        'DELETE',
        Uri.parse('http://localhost:8080/api/v1/watch-rules/${adultRule.id}'),
        headers: <String, String>{'x-api-key': memberAdultKey},
      ),
    );
    expect(revokedOwnerDelete.statusCode, 403);
    expect(
      ((jsonDecode(await revokedOwnerDelete.readAsString())
              as Map<String, Object?>)['error']
          as Map<String, Object?>)['code'],
      'adult_policy_denied',
    );
    expect(database.getWatchRuleById(adultRule.id), isNotNull);

    // Restore adult access and confirm adult admin can delete.
    database.updateUser(memberAdult.id, allowAdult: true);
    final adultAdminDelete = await app.handler(
      shelf.Request(
        'DELETE',
        Uri.parse('http://localhost:8080/api/v1/watch-rules/${adultRule.id}'),
        headers: <String, String>{'x-api-key': adminAdultKey},
      ),
    );
    expect(adultAdminDelete.statusCode, 204);
    expect(database.getWatchRuleById(adultRule.id), isNull);

    // R5-L3: Canonical coverUrl `/api/v1/covers/manga/${testStore.key}/<adultId>` is detected as adult
    // in CoverStore.isCoverUrlAdult and POST /api/v1/requests.
    final r5l3AdultMedia = CanonicalMediaId(
      mediaType: MediaType.manga,
      providerId: testStore.key,
      externalId: 'RJ950001',
    );
    database.upsertLibraryItem(
      id: r5l3AdultMedia,
      title: 'Adult Canonical Cover Target',
      isAdult: true,
    );
    expect(
      app.coverStore.isCoverUrlAdult(
        '/api/v1/covers/manga/${testStore.key}/RJ950001',
      ),
      isTrue,
    );
    expect(
      app.coverStore.isCoverUrlAdult(
        '/api/v1/covers/manga/${testStore.key}/RJ950001?size=lg#top',
      ),
      isTrue,
    );
    expect(
      app.coverStore.isCoverUrlAdult(
        '/api/v1/covers/manga/${testStore.key}/%ZZ',
      ),
      isFalse,
    );

    final sfwCoverReq = await app.handler(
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
          'externalId': '950002',
          'title': 'Cross Cover Smuggle SFW',
          'isAdult': false,
          'coverUrl': '/api/v1/covers/manga/${testStore.key}/RJ950001',
        }),
      ),
    );
    expect(sfwCoverReq.statusCode, 403);
    expect(
      ((jsonDecode(await sfwCoverReq.readAsString())
              as Map<String, Object?>)['error']
          as Map<String, Object?>)['code'],
      'adult_policy_denied',
    );

    final adultCoverReq = await app.handler(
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
          'externalId': '950003',
          'title': 'Cross Cover Smuggle Adult',
          'isAdult': false,
          'coverUrl': '/api/v1/covers/manga/${testStore.key}/RJ950001',
        }),
      ),
    );
    expect(adultCoverReq.statusCode, 201);
    final adultCoverReqJson =
        jsonDecode(await adultCoverReq.readAsString()) as Map<String, Object?>;
    expect(adultCoverReqJson['isAdult'], isTrue);
  });

  group('Duplicate active request protection', () {
    test('rejects active duplicates with 409 without consuming quota and permits re-request after terminal statuses', () async {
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
      final member = database.createUser(
        username: 'member',
        displayName: 'Member',
        role: UserRole.user,
        allowAdult: false,
        quotaLimit: 10,
      );
      final adminKey =
          app.authService.createPersonalApiKey(user: admin, name: 'a')['key']
              as String;
      final memberKey =
          app.authService.createPersonalApiKey(user: member, name: 'm')['key']
              as String;

      for (final activeStatus in const <RequestStatus>[
        RequestStatus.pending,
        RequestStatus.approved,
        RequestStatus.submitted,
        RequestStatus.downloading,
        RequestStatus.processing,
      ]) {
        final extId = 'dup-active-${activeStatus.wireValue}';
        database.createMediaRequest(
          mediaId: CanonicalMediaId(
            mediaType: MediaType.movie,
            providerId: 'tmdb',
            externalId: extId,
          ),
          title: 'Active ${activeStatus.wireValue}',
          isAdult: false,
          requestedByUserId: member.id,
          status: activeStatus,
        );
        final quotaBefore = app.authService.countUserQuotaUsed(member);
        final dupResp = await app.handler(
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
              'externalId': extId,
              'title': 'Active Duplicate',
              'isAdult': false,
            }),
          ),
        );
        expect(
          dupResp.statusCode,
          409,
          reason: 'Expected 409 for active status ${activeStatus.wireValue}',
        );
        final err =
            (jsonDecode(await dupResp.readAsString())
                    as Map<String, Object?>)['error']
                as Map<String, Object?>;
        expect(err['code'], 'duplicate_active_request');
        expect(app.authService.countUserQuotaUsed(member), quotaBefore);
      }

      for (final terminalStatus in const <RequestStatus>[
        RequestStatus.available,
        RequestStatus.failed,
        RequestStatus.cancelled,
        RequestStatus.denied,
      ]) {
        final extId = 'dup-terminal-${terminalStatus.wireValue}';
        database.createMediaRequest(
          mediaId: CanonicalMediaId(
            mediaType: MediaType.movie,
            providerId: 'tmdb',
            externalId: extId,
          ),
          title: 'Terminal ${terminalStatus.wireValue}',
          isAdult: false,
          requestedByUserId: member.id,
          status: terminalStatus,
        );
        final retryResp = await app.handler(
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
              'externalId': extId,
              'title': 'Re-requested Movie',
              'isAdult': false,
            }),
          ),
        );
        expect(
          retryResp.statusCode,
          201,
          reason:
              'Expected 201 after terminal status ${terminalStatus.wireValue}',
        );
      }

      // Non-adult user hitting an active adult request receives 403 adult_policy_denied (never 409).
      final adultMediaId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'custom',
        externalId: 'ADULT-DUP-1',
      );
      database.createMediaRequest(
        mediaId: adultMediaId,
        title: 'Secret Adult Request',
        isAdult: true,
        requestedByUserId: admin.id,
        status: RequestStatus.downloading,
      );
      final sfwAttempt = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8080/api/v1/requests'),
          headers: <String, String>{
            'x-api-key': memberKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{
            'mediaType': 'manga',
            'providerId': 'custom',
            'externalId': 'ADULT-DUP-1',
            'title': 'Probed Title',
            'isAdult': false,
          }),
        ),
      );
      expect(sfwAttempt.statusCode, 403);
      expect(
        ((jsonDecode(await sfwAttempt.readAsString())
                as Map<String, Object?>)['error']
            as Map<String, Object?>)['code'],
        'adult_policy_denied',
      );

      // Direct repository call also fails closed with adult_policy_denied (race protection).
      expect(
        () => database.createMediaRequestWithQuota(
          mediaId: adultMediaId,
          title: 'Race Probe',
          isAdult: false,
          allowAdult: false,
          requestedByUserId: member.id,
          enforceQuota: true,
          quotaLimit: 10,
          quotaWindowStartUtc: DateTime.utc(2026, 1, 1),
        ),
        throwsA(
          isA<ForbiddenError>().having(
            (error) => error.code,
            'code',
            'adult_policy_denied',
          ),
        ),
      );

      // Adult admin receives 409 duplicate_active_request on the same active adult item.
      final adminAttempt = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8080/api/v1/requests'),
          headers: <String, String>{
            'x-api-key': adminKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{
            'mediaType': 'manga',
            'providerId': 'custom',
            'externalId': 'ADULT-DUP-1',
            'title': 'Admin Dup',
            'isAdult': true,
          }),
        ),
      );
      expect(adminAttempt.statusCode, 409);
      expect(
        ((jsonDecode(await adminAttempt.readAsString())
                as Map<String, Object?>)['error']
            as Map<String, Object?>)['code'],
        'duplicate_active_request',
      );
    });
  });
}
