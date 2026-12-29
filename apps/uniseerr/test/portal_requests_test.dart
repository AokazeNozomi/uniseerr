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
        if (path == '/api/v3/series' && request.method == 'GET') {
          return http.Response('[]', 200);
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
      if (host == 'phonarr' &&
          request.url.path == '/api/v1/library/RJ123456/extras/art.png') {
        return http.Response.bytes(validPngBytes, 200);
      }
      if (host == 'phonarr' && path == '/api/v1/library/RJ123456/extras') {
        return http.Response(
          jsonEncode(<String, Object?>{
            'items': <Map<String, Object?>>[
              <String, Object?>{
                'relativePath': 'art.png',
                'name': 'art.png',
                'sizeBytes': validPngBytes.length,
                'isRasterImage': true,
                'contentType': 'image/png',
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

    // 5. Removed extras file proxy route returns 404.
    final extraFile = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8080/api/v1/library/audio/${testStore.key}/RJ123456/extras/file?id=art.png',
        ),
        headers: <String, String>{'x-api-key': userKey},
      ),
    );
    expect(extraFile.statusCode, 404);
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
        tmdbApiKey: 'tmdb-key',
        anilistEnabled: false,
      ),
      database: database,
      internalHttpClient: mockInternal,
      notificationHttpClient: mockNotify,
      metadataHttpClient: mockTmdb,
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

    test('pollActiveRequests polls Fulfillment in batches, reconciles Scryer/Radarr/Sonarr ownership, honors monotonicity, and isolates errors', () async {
      final now = DateTime.utc(2026, 12, 27, 21, 0);
      final notifications = <({String url, String eventType})>[];
      final statusBatchSizes = <int>[];
      final database = UniseerrDatabase.inMemory()
        ..setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw')
        ..setSetting('adultWebhookUrl', 'https://hooks.example.com/adult')
        ..createInstance(
          id: 'inkarr-ok',
          kind: ServiceInstanceKind.inkarr,
          name: 'Inkarr OK',
          baseUrl: 'http://inkarr-ok:8092',
          apiKey: 'ink-key',
          mediaTypes: const <MediaType>[MediaType.manga],
        )
        ..createInstance(
          id: 'inkarr-down',
          kind: ServiceInstanceKind.inkarr,
          name: 'Inkarr Down',
          baseUrl: 'http://inkarr-down:8092',
          apiKey: 'ink-down-key',
          mediaTypes: const <MediaType>[MediaType.manga],
        )
        ..createInstance(
          id: 'scryer-1',
          kind: ServiceInstanceKind.scryer,
          name: 'Scryer',
          baseUrl: 'http://scryer-1:8080',
          apiKey: 'sc-key',
          mediaTypes: const <MediaType>[MediaType.anime],
        );

      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          allowAdultContent: true,
          anilistEnabled: false,
        ),
        database: database,
        clock: () => now,
        internalHttpClient: MockClient((request) async {
          if (request.url.host == 'inkarr-down') {
            return http.Response('offline', 503);
          }
          if (request.url.host == 'inkarr-ok' &&
              request.url.path == '/api/v1/system/status') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'appName': 'Inkarr',
                'version': '0.5.0',
                'mediaType': 'manga',
                'capabilities': <String>['hydrate'],
                'providers': const <String>[],
              }),
              200,
            );
          }
          if (request.url.host == 'inkarr-ok' &&
              request.url.path == '/api/v1/requests/status') {
            final ids =
                (request.url.queryParametersAll['ids'] ?? const <String>[])
                    .expand((value) => value.split(','))
                    .map((value) => value.trim())
                    .where((value) => value.isNotEmpty)
                    .toList();
            statusBatchSizes.add(ids.length);
            return http.Response(
              jsonEncode(<String, Object?>{
                'items': <Map<String, Object?>>[
                  if (ids.contains('rem-complete'))
                    <String, Object?>{
                      'remoteRequestId': 'rem-complete',
                      'status': 'completed',
                      'progressPercent': 100.0,
                      'stage': 'completed',
                      'libraryExternalId': 'M-DONE',
                      'isAdult': false,
                    },
                  if (ids.contains('rem-adult'))
                    <String, Object?>{
                      'remoteRequestId': 'rem-adult',
                      'status': 'completed',
                      'progressPercent': 100.0,
                      'stage': 'completed',
                      'libraryExternalId': 'M-ADULT',
                    },
                  if (ids.contains('rem-fetch-fail'))
                    <String, Object?>{
                      'remoteRequestId': 'rem-fetch-fail',
                      'status': 'completed',
                      'progressPercent': 100.0,
                      'stage': 'completed',
                      'libraryExternalId': 'M-PRESERVE',
                    },
                  if (ids.contains('rem-fail-closed'))
                    <String, Object?>{
                      'remoteRequestId': 'rem-fail-closed',
                      'status': 'completed',
                      'progressPercent': 100.0,
                      'stage': 'completed',
                      'libraryExternalId': 'M-FAIL-CLOSED',
                    },
                  if (ids.contains('rem-existing-lib'))
                    <String, Object?>{
                      'remoteRequestId': 'rem-existing-lib',
                      'status': 'downloading',
                      'progressPercent': 45.0,
                      'stage': 'downloading',
                    },
                  if (ids.contains('rem-stale'))
                    <String, Object?>{
                      'remoteRequestId': 'rem-stale',
                      'status': 'downloading',
                      'progressPercent': 20.0,
                      'stage': 'downloading',
                    },
                ],
              }),
              200,
            );
          }
          if (request.url.host == 'inkarr-ok' &&
              request.url.path == '/api/v1/library/M-DONE') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'externalId': 'M-DONE',
                'providerId': 'prov',
                'canonicalIds': <String, String>{
                  'prov': 'M-DONE',
                  'anilist': '4242',
                },
                'title': 'Completed Manga',
                'subtitle': 'Vol. 1',
                'isAdult': false,
                'capabilitiesState': <String, Object?>{
                  'hasComicInfo': true,
                  'format': 'cbz',
                },
                'updatedAt': '2026-12-27T21:00:00.000000Z',
              }),
              200,
            );
          }
          if (request.url.host == 'inkarr-ok' &&
              request.url.path == '/api/v1/library/M-ADULT') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'externalId': 'M-ADULT',
                'providerId': 'prov',
                'canonicalIds': <String, String>{'prov': 'M-ADULT'},
                'title': 'Promoted Adult Manga',
                'isAdult': true,
                'capabilitiesState': <String, Object?>{'format': 'cbz'},
                'updatedAt': '2026-12-27T21:00:00.000000Z',
              }),
              200,
            );
          }
          if (request.url.host == 'inkarr-ok' &&
              (request.url.path == '/api/v1/library/M-PRESERVE' ||
                  request.url.path == '/api/v1/library/M-FAIL-CLOSED')) {
            return http.Response('unavailable', 503);
          }
          return http.Response('unexpected', 404);
        }),
        notificationHttpClient: MockClient((request) async {
          final payload = jsonDecode(request.body) as Map<String, Object?>;
          notifications.add((
            url: request.url.toString(),
            eventType: payload['event'] as String,
          ));
          return http.Response('{"ok":true}', 200);
        }),
      );
      addTearDown(app.close);

      final doneReq = database.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'prov',
          externalId: 'M-DONE',
        ),
        title: 'Completed Manga',
        isAdult: false,
        status: RequestStatus.submitted,
        fulfillmentInstanceId: 'inkarr-ok',
        remoteRequestId: 'rem-complete',
        now: now,
      );
      final adultReq = database.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'prov',
          externalId: 'M-ADULT',
        ),
        title: 'Promoted Adult Manga',
        isAdult: false,
        status: RequestStatus.submitted,
        fulfillmentInstanceId: 'inkarr-ok',
        remoteRequestId: 'rem-adult',
        now: now,
      );
      database.upsertLibraryItem(
        id: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'prov',
          externalId: 'M-ADULT',
        ),
        canonicalIds: const <String, String>{'prov': 'M-ADULT'},
        title: 'Promoted Adult Manga',
        isAdult: true,
        instanceId: 'inkarr-ok',
        updatedAt: now,
      );
      final preserveReq = database.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'prov',
          externalId: 'M-PRESERVE',
        ),
        title: 'Preserved Manga',
        isAdult: true,
        status: RequestStatus.submitted,
        fulfillmentInstanceId: 'inkarr-ok',
        remoteRequestId: 'rem-fetch-fail',
        now: now,
      );
      database.upsertLibraryItem(
        id: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'prov',
          externalId: 'M-PRESERVE',
        ),
        canonicalIds: const <String, String>{'prov': 'M-PRESERVE', 'mal': '99'},
        title: 'Preserved Manga',
        subtitle: 'Original Subtitle',
        isAdult: true,
        instanceId: 'inkarr-ok',
        playbackUrl: 'https://komga.example/book/1',
        coverRef: '/api/v1/covers/sfw/m-preserve',
        capabilitiesState: const <String, Object?>{
          'capabilities': <String, Object?>{'hydrate': true},
          'format': 'cbz',
        },
        updatedAt: now,
      );
      final failClosedReq = database.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'prov',
          externalId: 'M-FAIL-CLOSED',
        ),
        title: 'Unverified Completion Manga',
        isAdult: false,
        status: RequestStatus.submitted,
        fulfillmentInstanceId: 'inkarr-ok',
        remoteRequestId: 'rem-fail-closed',
        now: now,
      );
      final existingLibReq = database.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'prov',
          externalId: 'M-EXISTING',
        ),
        title: 'Existing Upgrade Manga',
        isAdult: false,
        status: RequestStatus.submitted,
        fulfillmentInstanceId: 'inkarr-ok',
        remoteRequestId: 'rem-existing-lib',
        now: now,
      );
      database.upsertLibraryItem(
        id: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'prov',
          externalId: 'M-EXISTING',
        ),
        canonicalIds: const <String, String>{'prov': 'M-EXISTING'},
        title: 'Existing Upgrade Manga',
        isAdult: false,
        instanceId: 'inkarr-ok',
        updatedAt: now,
      );
      final staleReq = database.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'prov',
          externalId: 'M-STALE',
        ),
        title: 'Processing Manga',
        isAdult: false,
        status: RequestStatus.processing,
        progressPercent: 80,
        fulfillmentInstanceId: 'inkarr-ok',
        remoteRequestId: 'rem-stale',
        now: now,
      );
      // Add extra active requests so batch polling crosses the 100-ID chunk boundary.
      for (var i = 0; i < 98; i++) {
        database.createMediaRequest(
          mediaId: CanonicalMediaId(
            mediaType: MediaType.manga,
            providerId: 'prov',
            externalId: 'M-BULK-$i',
          ),
          title: 'Bulk Manga $i',
          isAdult: false,
          status: RequestStatus.submitted,
          fulfillmentInstanceId: 'inkarr-ok',
          remoteRequestId: 'rem-bulk-$i',
          now: now,
        );
      }
      database.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'prov',
          externalId: 'M-DOWN',
        ),
        title: 'Down Instance Manga',
        isAdult: false,
        status: RequestStatus.submitted,
        fulfillmentInstanceId: 'inkarr-down',
        remoteRequestId: 'rem-down',
        now: now,
      );
      final scryerReq = database.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.anime,
          providerId: 'anilist',
          externalId: '185515',
        ),
        title: 'Multi-Season Anime',
        isAdult: false,
        status: RequestStatus.downloading,
        progressPercent: 50,
        fulfillmentInstanceId: 'scryer-1',
        now: now,
      );
      database.upsertLibraryItem(
        id: CanonicalMediaId(
          mediaType: MediaType.anime,
          providerId: 'anilist',
          externalId: '158559',
        ),
        canonicalIds: const <String, String>{'anilist': '158559'},
        title: 'Multi-Season Anime',
        isAdult: false,
        instanceId: 'scryer-1',
        capabilitiesState: const <String, Object?>{
          'externalIds': <String, List<String>>{
            'anilist': <String>['158559', '185515'],
          },
        },
        updatedAt: now,
      );

      final summary = await app.requestService.pollActiveRequests();
      expect(summary['errors'], 1);
      expect(statusBatchSizes, equals(<int>[100, 4]));
      expect(
        database.getMediaRequestById(doneReq.id)!.status,
        RequestStatus.available,
      );
      final doneItem = database.getLibraryItem(
        CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'prov',
          externalId: 'M-DONE',
        ),
      )!;
      expect(doneItem.canonicalIds['prov'], 'M-DONE');

      // Locally adult library item ratchets request & notifies ONLY adult webhook.
      expect(database.getMediaRequestById(adultReq.id)!.isAdult, isTrue);
      expect(
        database
            .getLibraryItem(
              CanonicalMediaId(
                mediaType: MediaType.manga,
                providerId: 'prov',
                externalId: 'M-ADULT',
              ),
            )!
            .isAdult,
        isTrue,
      );
      expect(
        notifications
            .where((n) => n.url == 'https://hooks.example.com/adult')
            .toList(),
        hasLength(2),
      );
      expect(
        notifications
            .where((n) => n.url == 'https://hooks.example.com/sfw')
            .toList(),
        hasLength(2),
      );

      // Without isAdult from a mixed (!instance.isAdult) instance, polling fails closed:
      // request becomes available, but no unverified is_adult=0 library row is promoted.
      expect(
        database.getMediaRequestById(failClosedReq.id)!.status,
        RequestStatus.available,
      );
      expect(
        database.getLibraryItem(
          CanonicalMediaId(
            mediaType: MediaType.manga,
            providerId: 'prov',
            externalId: 'M-FAIL-CLOSED',
          ),
        ),
        isNull,
      );

      // Completion preserves same-instance metadata & derived capabilities.
      expect(
        database.getMediaRequestById(preserveReq.id)!.status,
        RequestStatus.available,
      );
      final preservedItem = database.getLibraryItem(
        CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'prov',
          externalId: 'M-PRESERVE',
        ),
      )!;
      expect(preservedItem.canonicalIds['mal'], '99');
      expect(preservedItem.subtitle, 'Original Subtitle');
      expect(preservedItem.playbackUrl, 'https://komga.example/book/1');
      expect(preservedItem.coverRef, '/api/v1/covers/sfw/m-preserve');
      expect(
        (preservedItem.capabilitiesState['capabilities'] as Map)['hydrate'],
        isTrue,
      );

      // Authoritative in-progress Inkarr job is NOT prematurely completed by existing library row.
      expect(
        database.getMediaRequestById(existingLibReq.id)!.status,
        RequestStatus.downloading,
      );
      expect(
        database.getMediaRequestById(staleReq.id)!.status,
        RequestStatus.processing,
      );
      expect(
        database.getMediaRequestById(scryerReq.id)!.status,
        RequestStatus.available,
      );
      expect(
        notifications.where((n) => n.eventType == 'request_available'),
        hasLength(4),
      );

      // Non-numeric extrasCount must not throw during serialization.
      final serialized = PortalSerializers.libraryItem(
        LibraryItemRecord(
          mediaType: MediaType.audio,
          providerId: 'prov',
          externalId: 'BAD-EXTRAS',
          canonicalIds: const <String, String>{},
          title: 'Bad Extras Count',
          isAdult: false,
          capabilitiesState: const <String, Object?>{'extrasCount': 'invalid'},
          updatedAt: now,
        ),
      );
      expect((serialized['capabilities'] as Map)['extrasGallery'], isNot(true));
    });

    test('pollActiveRequests ownership reconciliation checks coverStore adult status and ratchets matched library items', () async {
      final now = DateTime.utc(2026, 12, 27, 21, 30);
      final notifications = <({String url, String eventType})>[];
      final database = UniseerrDatabase.inMemory()
        ..setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw')
        ..setSetting('adultWebhookUrl', 'https://hooks.example.com/adult')
        ..createInstance(
          id: 'scryer-1',
          kind: ServiceInstanceKind.scryer,
          name: 'Scryer',
          baseUrl: 'http://scryer-1:8080',
          apiKey: 'sc-key',
          mediaTypes: const <MediaType>[MediaType.anime],
        );

      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          allowAdultContent: true,
          anilistEnabled: false,
        ),
        database: database,
        clock: () => now,
        notificationHttpClient: MockClient((request) async {
          final payload = jsonDecode(request.body) as Map<String, Object?>;
          notifications.add((
            url: request.url.toString(),
            eventType: payload['event'] as String,
          ));
          return http.Response('{"ok":true}', 200);
        }),
      );
      addTearDown(app.close);

      final reqMediaId = CanonicalMediaId(
        mediaType: MediaType.anime,
        providerId: 'anilist',
        externalId: '185515',
      );
      final matchedMediaId = CanonicalMediaId(
        mediaType: MediaType.anime,
        providerId: 'anilist',
        externalId: '158559',
      );
      final req = database.createMediaRequest(
        mediaId: reqMediaId,
        title: 'Ratcheted Anime',
        isAdult: false,
        status: RequestStatus.downloading,
        progressPercent: 50,
        fulfillmentInstanceId: 'scryer-1',
        now: now,
      );
      // CoverStore marks the requested ID adult after request creation without ratcheting media_requests.
      app.coverStore.registerCover(
        mediaId: reqMediaId,
        isAdult: true,
        remoteUrl: 'https://s4.anilist.co/file/anilistcdn/cover/185515.jpg',
      );
      database.upsertLibraryItem(
        id: matchedMediaId,
        canonicalIds: const <String, String>{'anilist': '158559'},
        title: 'Ratcheted Anime',
        isAdult: false,
        instanceId: 'scryer-1',
        capabilitiesState: const <String, Object?>{
          'externalIds': <String, List<String>>{
            'anilist': <String>['158559', '185515'],
          },
        },
        updatedAt: now,
      );

      await app.requestService.pollActiveRequests();
      expect(
        database.getMediaRequestById(req.id)!.status,
        RequestStatus.available,
      );
      expect(database.getMediaRequestById(req.id)!.isAdult, isTrue);
      expect(database.getLibraryItem(matchedMediaId)!.isAdult, isTrue);
      expect(
        notifications.where((n) => n.url == 'https://hooks.example.com/sfw'),
        isEmpty,
      );
      expect(
        notifications.where((n) => n.url == 'https://hooks.example.com/adult'),
        hasLength(1),
      );
    });

    test('pollActiveRequests ownership reconciliation prefers older adult alias row over newer SFW alias row', () async {
      final earlier = DateTime.utc(2026, 12, 27, 19, 0);
      final later = DateTime.utc(2026, 12, 27, 22, 0);
      final notifications = <({String url, String eventType})>[];
      final database = UniseerrDatabase.inMemory()
        ..setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw')
        ..setSetting('adultWebhookUrl', 'https://hooks.example.com/adult')
        ..createInstance(
          id: 'scryer-1',
          kind: ServiceInstanceKind.scryer,
          name: 'Scryer',
          baseUrl: 'http://scryer-1:8080',
          apiKey: 'sc-key',
          mediaTypes: const <MediaType>[MediaType.anime],
        );

      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          allowAdultContent: true,
          anilistEnabled: false,
        ),
        database: database,
        clock: () => later,
        notificationHttpClient: MockClient((request) async {
          final payload = jsonDecode(request.body) as Map<String, Object?>;
          notifications.add((
            url: request.url.toString(),
            eventType: payload['event'] as String,
          ));
          return http.Response('{"ok":true}', 200);
        }),
      );
      addTearDown(app.close);

      final req = database.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.anime,
          providerId: 'anilist',
          externalId: '185515',
        ),
        title: 'Ambiguous Alias Anime',
        isAdult: false,
        status: RequestStatus.downloading,
        progressPercent: 50,
        fulfillmentInstanceId: 'scryer-1',
        now: earlier,
      );
      // Older adult alias row.
      database.upsertLibraryItem(
        id: CanonicalMediaId(
          mediaType: MediaType.tv,
          providerId: 'tvdb',
          externalId: '999',
        ),
        canonicalIds: const <String, String>{'anilist': '185515'},
        title: 'Adult Alias',
        isAdult: true,
        instanceId: 'scryer-1',
        updatedAt: earlier,
      );
      // Newer SFW alias row.
      database.upsertLibraryItem(
        id: CanonicalMediaId(
          mediaType: MediaType.anime,
          providerId: 'anilist',
          externalId: '158559',
        ),
        canonicalIds: const <String, String>{'anilist': '158559'},
        title: 'SFW Alias',
        isAdult: false,
        instanceId: 'scryer-1',
        capabilitiesState: const <String, Object?>{
          'externalIds': <String, List<String>>{
            'anilist': <String>['158559', '185515'],
          },
        },
        updatedAt: later,
      );

      await app.requestService.pollActiveRequests();
      expect(database.getMediaRequestById(req.id)!.isAdult, isTrue);
      expect(
        notifications.where((n) => n.url == 'https://hooks.example.com/sfw'),
        isEmpty,
      );
      expect(
        notifications.where((n) => n.url == 'https://hooks.example.com/adult'),
        hasLength(1),
      );
    });

    test('pollActiveRequests ratchets job.isAdult=true and fails closed when job.isAdult is null on mixed instances', () async {
      final now = DateTime.utc(2026, 12, 28, 10, 0);
      final notifications = <({String url, String eventType})>[];
      final database = UniseerrDatabase.inMemory()
        ..setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw')
        ..setSetting('adultWebhookUrl', 'https://hooks.example.com/adult')
        ..createInstance(
          id: 'inkarr-mixed',
          kind: ServiceInstanceKind.inkarr,
          name: 'Inkarr Mixed',
          baseUrl: 'http://inkarr-mixed:8091',
          apiKey: 'ink-mixed-key',
          mediaTypes: const <MediaType>[MediaType.manga],
          isAdult: false,
        )
        ..createInstance(
          id: 'inkarr-adult-inst',
          kind: ServiceInstanceKind.inkarr,
          name: 'Inkarr Adult',
          baseUrl: 'http://inkarr-adult-inst:8092',
          apiKey: 'ink-adult-key',
          mediaTypes: const <MediaType>[MediaType.manga],
          isAdult: true,
        );

      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          allowAdultContent: true,
          anilistEnabled: false,
        ),
        database: database,
        clock: () => now,
        internalHttpClient: MockClient((request) async {
          if (request.url.path != '/api/v1/requests/status') {
            return http.Response('unexpected', 404);
          }
          if (request.url.host == 'inkarr-mixed') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'items': <Map<String, Object?>>[
                  <String, Object?>{
                    'remoteRequestId': 'rem-explicit-adult',
                    'status': 'completed',
                    'progressPercent': 100.0,
                    'stage': 'completed',
                    'libraryExternalId': 'M-EXP-ADULT',
                    'isAdult': true,
                  },
                  <String, Object?>{
                    'remoteRequestId': 'rem-unknown-mixed',
                    'status': 'completed',
                    'progressPercent': 100.0,
                    'stage': 'completed',
                    'libraryExternalId': 'M-UNKNOWN-MIXED',
                  },
                ],
              }),
              200,
            );
          }
          if (request.url.host == 'inkarr-adult-inst') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'items': <Map<String, Object?>>[
                  <String, Object?>{
                    'remoteRequestId': 'rem-adult-instance',
                    'status': 'completed',
                    'progressPercent': 100.0,
                    'stage': 'completed',
                    'libraryExternalId': 'M-ADULT-INST',
                  },
                ],
              }),
              200,
            );
          }
          return http.Response('unexpected', 404);
        }),
        notificationHttpClient: MockClient((request) async {
          final payload = jsonDecode(request.body) as Map<String, Object?>;
          notifications.add((
            url: request.url.toString(),
            eventType: payload['event'] as String,
          ));
          return http.Response('{"ok":true}', 200);
        }),
      );
      addTearDown(app.close);

      final explicitAdultId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'prov',
        externalId: 'M-EXP-ADULT',
      );
      final unknownMixedId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'prov',
        externalId: 'M-UNKNOWN-MIXED',
      );
      final adultInstId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'prov',
        externalId: 'M-ADULT-INST',
      );

      final explicitAdultReq = database.createMediaRequest(
        mediaId: explicitAdultId,
        title: 'Explicit Adult Via Poll',
        isAdult: false,
        status: RequestStatus.submitted,
        fulfillmentInstanceId: 'inkarr-mixed',
        remoteRequestId: 'rem-explicit-adult',
        now: now,
      );
      final unknownMixedReq = database.createMediaRequest(
        mediaId: unknownMixedId,
        title: 'Unknown Adult On Mixed Instance',
        isAdult: false,
        status: RequestStatus.submitted,
        fulfillmentInstanceId: 'inkarr-mixed',
        remoteRequestId: 'rem-unknown-mixed',
        now: now,
      );
      final adultInstReq = database.createMediaRequest(
        mediaId: adultInstId,
        title: 'Null Flag On Adult Instance',
        isAdult: false,
        status: RequestStatus.submitted,
        fulfillmentInstanceId: 'inkarr-adult-inst',
        remoteRequestId: 'rem-adult-instance',
        now: now,
      );

      await app.requestService.pollActiveRequests();

      // (a) explicit job.isAdult == true ratchets request + library_items and routes ONLY to adultWebhookUrl
      final reloadedExplicit = database.getMediaRequestById(
        explicitAdultReq.id,
      )!;
      expect(reloadedExplicit.status, RequestStatus.available);
      expect(reloadedExplicit.isAdult, isTrue);
      final explicitItem = database.getLibraryItem(explicitAdultId)!;
      expect(explicitItem.isAdult, isTrue);

      // (b) job.isAdult == null on mixed (!instance.isAdult) instance fails closed:
      // no is_adult=0 library_items row and no sfwWebhookUrl notification.
      final reloadedUnknown = database.getMediaRequestById(unknownMixedReq.id)!;
      expect(reloadedUnknown.status, RequestStatus.available);
      expect(database.getLibraryItem(unknownMixedId), isNull);

      // (c) job.isAdult == null on dedicated adult (instance.isAdult == true) promotes as adult
      final reloadedAdultInst = database.getMediaRequestById(adultInstReq.id)!;
      expect(reloadedAdultInst.status, RequestStatus.available);
      expect(reloadedAdultInst.isAdult, isTrue);
      expect(database.getLibraryItem(adultInstId)!.isAdult, isTrue);

      expect(
        notifications.where((n) => n.url == 'https://hooks.example.com/sfw'),
        isEmpty,
      );
      expect(
        notifications.where(
          (n) =>
              n.url == 'https://hooks.example.com/adult' &&
              n.eventType == 'request_available',
        ),
        hasLength(2),
      );
    });

    test('pollActiveRequests fails closed on failed status when job.isAdult is omitted on mixed instance', () async {
      final now = DateTime.utc(2026, 12, 29, 0, 30);
      final notifications = <({String url, String eventType})>[];
      final database = UniseerrDatabase.inMemory()
        ..setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw')
        ..setSetting('adultWebhookUrl', 'https://hooks.example.com/adult')
        ..createInstance(
          id: 'inkarr-mixed',
          kind: ServiceInstanceKind.inkarr,
          name: 'Inkarr Mixed',
          baseUrl: 'http://inkarr-mixed:8091',
          apiKey: 'ink-mixed-key',
          mediaTypes: const <MediaType>[MediaType.manga],
          isAdult: false,
        );

      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          allowAdultContent: true,
          anilistEnabled: false,
        ),
        database: database,
        clock: () => now,
        internalHttpClient: MockClient((request) async {
          if (request.url.path != '/api/v1/requests/status') {
            return http.Response('unexpected', 404);
          }
          return http.Response(
            jsonEncode(<String, Object?>{
              'items': <Map<String, Object?>>[
                <String, Object?>{
                  'remoteRequestId': 'rem-failed-omitted',
                  'status': 'failed',
                  'progressPercent': 0.0,
                  'stage': 'failed',
                  'error': 'upstream error',
                },
                <String, Object?>{
                  'remoteRequestId': 'rem-failed-sfw',
                  'status': 'failed',
                  'progressPercent': 0.0,
                  'stage': 'failed',
                  'error': 'sfw error',
                  'isAdult': false,
                },
                <String, Object?>{
                  'remoteRequestId': 'rem-failed-adult',
                  'status': 'failed',
                  'progressPercent': 0.0,
                  'stage': 'failed',
                  'error': 'adult error',
                  'isAdult': true,
                },
              ],
            }),
            200,
          );
        }),
        notificationHttpClient: MockClient((request) async {
          final payload = jsonDecode(request.body) as Map<String, Object?>;
          notifications.add((
            url: request.url.toString(),
            eventType: payload['event'] as String,
          ));
          return http.Response('{"ok":true}', 200);
        }),
      );
      addTearDown(app.close);

      final omittedReq = database.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'prov',
          externalId: 'M-FAIL-OMITTED',
        ),
        title: 'Failed Omitted Adult Flag',
        isAdult: false,
        status: RequestStatus.submitted,
        fulfillmentInstanceId: 'inkarr-mixed',
        remoteRequestId: 'rem-failed-omitted',
        now: now,
      );
      final sfwReq = database.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'prov',
          externalId: 'M-FAIL-SFW',
        ),
        title: 'Failed Explicit SFW',
        isAdult: false,
        status: RequestStatus.submitted,
        fulfillmentInstanceId: 'inkarr-mixed',
        remoteRequestId: 'rem-failed-sfw',
        now: now,
      );
      final adultReq = database.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'prov',
          externalId: 'M-FAIL-ADULT',
        ),
        title: 'Failed Explicit Adult',
        isAdult: false,
        status: RequestStatus.submitted,
        fulfillmentInstanceId: 'inkarr-mixed',
        remoteRequestId: 'rem-failed-adult',
        now: now,
      );

      await app.requestService.pollActiveRequests();

      expect(
        database.getMediaRequestById(omittedReq.id)!.status,
        RequestStatus.failed,
      );
      expect(
        database.getMediaRequestById(sfwReq.id)!.status,
        RequestStatus.failed,
      );
      expect(
        database.getMediaRequestById(adultReq.id)!.status,
        RequestStatus.failed,
      );
      expect(database.getMediaRequestById(adultReq.id)!.isAdult, isTrue);

      // Omitted job.isAdult on mixed instance must emit zero sfwWebhookUrl notifications.
      // Only explicit isAdult: false notifies sfwWebhookUrl; explicit isAdult: true notifies adultWebhookUrl.
      expect(
        notifications.where(
          (n) =>
              n.url == 'https://hooks.example.com/sfw' &&
              n.eventType == 'request_failed',
        ),
        hasLength(1),
      );
      expect(
        notifications.where(
          (n) =>
              n.url == 'https://hooks.example.com/adult' &&
              n.eventType == 'request_failed',
        ),
        hasLength(1),
      );
    });
  });
}
