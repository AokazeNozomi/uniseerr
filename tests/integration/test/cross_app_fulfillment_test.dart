import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkarr/inkarr.dart';
import 'package:path/path.dart' as path;
import 'package:phonarr/phonarr.dart';
import 'package:test/test.dart';
import 'package:uniseerr/uniseerr.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = createIntegrationTempDir('cross_app_');
  });

  test('UniSeerr, Inkarr, and Phonarr integrate over real loopback HTTP with zero internal mocks', () async {
    final now = integrationFixedNow;
    const inkarrApiKey = 'inkarr-loopback-key';
    const inkarrWebhookSecret = 'inkarr-loopback-webhook-secret';
    const phonarrApiKey = 'phonarr-loopback-key';
    const phonarrWebhookSecret = 'phonarr-loopback-webhook-secret';
    const inkarrInstanceId = 'inkarr-loopback';
    const phonarrInstanceId = 'phonarr-loopback';

    final uniseerrConfigDir = Directory(path.join(tempDir.path, 'uniseerr'));
    final inkarrConfigDir = Directory(path.join(tempDir.path, 'inkarr'));
    final inkarrDataDir = Directory(path.join(tempDir.path, 'inkarr-data'));
    final inkarrMangaDir = Directory(
      path.join(inkarrDataDir.path, 'media', 'manga'),
    );
    final inkarrDoujinshiDir = Directory(
      path.join(inkarrDataDir.path, 'doujinshi'),
    );
    final phonarrConfigDir = Directory(path.join(tempDir.path, 'phonarr'));
    final phonarrDataDir = Directory(path.join(tempDir.path, 'phonarr-data'));
    final phonarrAsmrDir = Directory(
      path.join(phonarrDataDir.path, 'media', 'asmr'),
    );
    final phonarrDoujinshiDir = Directory(
      path.join(phonarrDataDir.path, 'doujinshi'),
    );

    // 1. Start real UniSeerr loopback server (owns UniSeerr.db so close() releases it on Windows).
    uniseerrConfigDir.createSync(recursive: true);
    final uniseerrApp = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: uniseerrConfigDir.path,
        allowAdultContent: true,
        anilistEnabled: false,
      ),
      passwordHasher: const FastTestPasswordHasher(),
      clock: () => now,
    );
    final uniseerrDb = uniseerrApp.database;
    addTearDown(uniseerrApp.close);
    final uniseerrServer = await startLoopbackServer(uniseerrApp.handler);

    final admin = uniseerrDb.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
      allowAdult: true,
      now: now,
    );
    final sfwUser = uniseerrDb.createUser(
      username: 'reader',
      displayName: 'SFW Reader',
      role: UserRole.user,
      allowAdult: false,
      autoApprove: true,
      now: now,
    );
    final adultUser = uniseerrDb.createUser(
      username: 'adult-reader',
      displayName: 'Adult Reader',
      role: UserRole.user,
      allowAdult: true,
      autoApprove: true,
      now: now,
    );
    final adminKey =
        uniseerrApp.authService.createPersonalApiKey(
              user: admin,
              name: 'admin-key',
            )['key']!
            as String;
    final sfwKey =
        uniseerrApp.authService.createPersonalApiKey(
              user: sfwUser,
              name: 'sfw-key',
            )['key']!
            as String;
    final adultKey =
        uniseerrApp.authService.createPersonalApiKey(
              user: adultUser,
              name: 'adult-key',
            )['key']!
            as String;

    // 2. Start real Inkarr loopback server (only AniList external HTTP is faked).
    final inkarrApp = InkarrApp.create(
      config: InkarrConfig(
        configDir: inkarrConfigDir.path,
        dataDir: inkarrDataDir.path,
        mangaDir: inkarrMangaDir.path,
        doujinshiDir: inkarrDoujinshiDir.path,
        apiKey: inkarrApiKey,
        webhookUrl:
            '${uniseerrServer.baseUrl}/api/v1/webhooks/fulfillment/$inkarrInstanceId',
        webhookSecret: inkarrWebhookSecret,
        webhookInstanceId: inkarrInstanceId,
      ),
      clock: () => now,
      aniListHttpClient: MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, Object?>;
        final variables =
            (body['variables'] as Map?)?.cast<String, Object?>() ??
            const <String, Object?>{};
        final requestedId = variables['id'] as int?;
        return http.Response(
          jsonEncode(<String, Object?>{
            'data': <String, Object?>{
              'Media': <String, Object?>{
                'id': requestedId ?? 555,
                'isAdult': false,
                'siteUrl': 'https://anilist.co/manga/${requestedId ?? 555}',
                'countryOfOrigin': 'JP',
                'title': <String, Object?>{
                  'english': requestedId == 888
                      ? 'Hydrated Provider A'
                      : 'Hydrated Loopback Manga',
                },
                'genres': const <String>['Adventure'],
              },
            },
          }),
          200,
        );
      }),
    );
    addTearDown(inkarrApp.close);
    final inkarrServer = await startLoopbackServer(inkarrApp.handler);

    // Seed real packaged CBZ works in Inkarr (including colliding externalId + adult item).
    final mangaSourceA = Directory(path.join(tempDir.path, 'manga-src-a'));
    final mangaSourceB = Directory(path.join(tempDir.path, 'manga-src-b'));
    final adultMangaSource = Directory(
      path.join(tempDir.path, 'manga-src-adult'),
    );
    for (final dir in <Directory>[
      mangaSourceA,
      mangaSourceB,
      adultMangaSource,
    ]) {
      await dir.create(recursive: true);
      await File(path.join(dir.path, '0001.jpg'))
          .writeAsBytes(minimalJpegBytes);
    }

    final sharedInkarrA = await inkarrApp.libraryService.packageAndRecord(
      CbzPackageRequest(
        providerId: 'prov-a',
        externalId: 'SHARED-1',
        title: 'Inkarr Shared A',
        isAdult: false,
        isOneshot: true,
        sourceDirectory: mangaSourceA,
      ),
    );
    final sharedInkarrB = await inkarrApp.libraryService.packageAndRecord(
      CbzPackageRequest(
        providerId: 'prov-b',
        externalId: 'SHARED-1',
        title: 'Inkarr Shared B',
        isAdult: false,
        isOneshot: true,
        sourceDirectory: mangaSourceB,
      ),
    );
    await inkarrApp.libraryService.packageAndRecord(
      CbzPackageRequest(
        providerId: 'prov-a',
        externalId: 'ADULT-M-1',
        title: 'Adult Inkarr Work',
        isAdult: true,
        isOneshot: true,
        sourceDirectory: adultMangaSource,
      ),
    );
    // Force prov-b newer so unscoped findByExternalId would wrongly pick B.
    inkarrApp.database.works.upsert(
      sharedInkarrA.workRecord.copyWith(
        updatedAt: '2026-12-01T00:00:00.000000Z',
      ),
    );
    inkarrApp.database.works.upsert(
      sharedInkarrB.workRecord.copyWith(
        updatedAt: '2026-12-02T00:00:00.000000Z',
      ),
    );

    // 3. Start real Phonarr loopback server (only KeigoSub external HTTP is faked).
    final keigoCalls =
        <({String method, String path, Map<String, Object?> body})>[];
    final phonarrApp = PhonarrApp.create(
      config: PhonarrConfig(
        configDir: phonarrConfigDir.path,
        dataDir: phonarrDataDir.path,
        asmrDir: phonarrAsmrDir.path,
        doujinshiDir: phonarrDoujinshiDir.path,
        apiKey: phonarrApiKey,
        keigosubUrl: 'http://keigosub.invalid:8000',
        keigosubApiKey: 'keigosub-test-key',
        webhookUrl:
            '${uniseerrServer.baseUrl}/api/v1/webhooks/fulfillment/$phonarrInstanceId',
        webhookSecret: phonarrWebhookSecret,
        webhookInstanceId: phonarrInstanceId,
      ),
      clock: () => now,
      keigoSubHttpClient: MockClient((request) async {
        final body = request.body.isEmpty
            ? const <String, Object?>{}
            : (jsonDecode(request.body) as Map).cast<String, Object?>();
        keigoCalls.add((
          method: request.method,
          path: request.url.path,
          body: body,
        ));
        if (request.url.path == '/api/v1/jobs') {
          return http.Response(
            jsonEncode(<String, Object?>{'job_id': 'ks-1', 'status': 'queued'}),
            200,
          );
        }
        if (request.url.path == '/api/v1/render-lrc') {
          return http.Response(jsonEncode(<String, Object?>{'ok': true}), 200);
        }
        return http.Response('{}', 200);
      }),
    );
    addTearDown(phonarrApp.close);
    final phonarrServer = await startLoopbackServer(phonarrApp.handler);

    // Seed real Phonarr filesystem works including nested _extras/ and _scripts/.
    Future<void> seedPhonarrWork({
      required String folderName,
      required String providerId,
      required String externalId,
      required String title,
      required bool isAdult,
      required String extraSubPath,
      required List<int> extraBytes,
    }) async {
      final workDir = Directory(path.join(phonarrAsmrDir.path, folderName));
      final scriptsDir = Directory(path.join(workDir.path, '_scripts'));
      final extraFile = File(path.join(workDir.path, '_extras', extraSubPath));
      await scriptsDir.create(recursive: true);
      await extraFile.parent.create(recursive: true);
      await File(path.join(workDir.path, '01.flac')).writeAsBytes(<int>[1, 2]);
      await File(path.join(scriptsDir.path, '01.txt'))
          .writeAsString('sample script line');
      await extraFile.writeAsBytes(extraBytes);
      await File(path.join(workDir.path, '_extras', 'notes.svg'))
          .writeAsString('<svg xmlns="http://www.w3.org/2000/svg"/>');
      phonarrApp.database.works.upsert(
        AsmrWorkRecord(
          externalId: externalId,
          providerId: providerId,
          title: title,
          voiceActors: const <String>['CV A'],
          tags: const <String>['drama'],
          isAdult: isAdult,
          relativePath: folderName,
          trackCount: 1,
          hasScripts: true,
          hasExtras: true,
          extrasCount: 2,
          audioFormat: 'flac',
          updatedAt: formatSqliteUtcTimestamp(now),
        ),
      );
    }

    await seedPhonarrWork(
      folderName: 'work-a',
      providerId: 'prov-a',
      externalId: 'SHARED-1',
      title: 'Phonarr Shared A',
      isAdult: false,
      extraSubPath: path.join('booklet', '01.jpg'),
      extraBytes: minimalJpegBytes,
    );
    await seedPhonarrWork(
      folderName: 'work-b',
      providerId: 'prov-b',
      externalId: 'SHARED-1',
      title: 'Phonarr Shared B',
      isAdult: false,
      extraSubPath: path.join('booklet', '02.jpg'),
      extraBytes: minimalJpegBytes,
    );
    await seedPhonarrWork(
      folderName: 'work-adult',
      providerId: 'prov-a',
      externalId: 'ADULT-A-1',
      title: 'Adult Phonarr Work',
      isAdult: true,
      extraSubPath: path.join('booklet', 'secret.jpg'),
      extraBytes: minimalJpegBytes,
    );

    // 4. Register real Inkarr and Phonarr instances inside UniSeerr.
    uniseerrDb
      ..createInstance(
        id: inkarrInstanceId,
        kind: ServiceInstanceKind.inkarr,
        name: 'Loopback Inkarr',
        baseUrl: inkarrServer.baseUrl,
        apiKey: inkarrApiKey,
        webhookSecret: inkarrWebhookSecret,
        mediaTypes: const <MediaType>[MediaType.manga],
        isAdult: false,
        enabled: true,
        now: now,
      )
      ..createInstance(
        id: phonarrInstanceId,
        kind: ServiceInstanceKind.phonarr,
        name: 'Loopback Phonarr',
        baseUrl: phonarrServer.baseUrl,
        apiKey: phonarrApiKey,
        webhookSecret: phonarrWebhookSecret,
        mediaTypes: const <MediaType>[MediaType.audio],
        isAdult: false,
        enabled: true,
        now: now,
      );

    final httpClient = http.Client();
    addTearDown(httpClient.close);

    Future<http.Response> sendPortal(
      String method,
      String requestPath, {
      required String apiKey,
      Object? body,
    }) async {
      final req = http.Request(
        method,
        Uri.parse('${uniseerrServer.baseUrl}$requestPath'),
      )..headers['x-api-key'] = apiKey;
      if (body != null) {
        req.headers['content-type'] = 'application/json';
        req.body = jsonEncode(body);
      } else if (method == 'POST' || method == 'PUT' || method == 'PATCH') {
        req.headers['content-type'] = 'application/json';
        req.body = '{}';
      }
      return http.Response.fromStream(await httpClient.send(req));
    }

    // 5. Real UniSeerr -> Inkarr request dispatch + signed webhook callback.
    final createResp = await sendPortal(
      'POST',
      '/api/v1/requests',
      apiKey: sfwKey,
      body: const <String, Object?>{
        'mediaType': 'manga',
        'providerId': 'prov-a',
        'externalId': 'REQ-MANGA-1',
        'title': 'Requested Manga',
        'isAdult': false,
      },
    );
    expect(createResp.statusCode, 201);
    final createdReq = jsonDecode(createResp.body) as Map<String, Object?>;
    expect(createdReq['status'], 'queued');
    final remoteRequestId = uniseerrDb
        .getMediaRequestById(int.parse(createdReq['id'] as String))!
        .remoteRequestId!;
    expect(inkarrApp.database.requests.findById(remoteRequestId), isNotNull);

    // Cancel request over real loopback HTTP -> Inkarr marks cancelled and fires signed webhook.
    final cancelResp = await sendPortal(
      'POST',
      '/api/v1/requests/${createdReq['id']}/cancel',
      apiKey: sfwKey,
    );
    expect(cancelResp.statusCode, 200);
    expect(
      inkarrApp.database.requests.findById(remoteRequestId)!.status,
      'cancelled',
    );

    // Also verify an Inkarr-originated completion webhook transitions UniSeerr request to available.
    final req2Resp = await sendPortal(
      'POST',
      '/api/v1/requests',
      apiKey: sfwKey,
      body: const <String, Object?>{
        'mediaType': 'manga',
        'providerId': 'prov-a',
        'externalId': 'SHARED-1',
        'title': 'Inkarr Shared A',
        'isAdult': false,
      },
    );
    expect(req2Resp.statusCode, 201);
    final req2Id = int.parse(
      (jsonDecode(req2Resp.body) as Map<String, Object?>)['id'] as String,
    );
    final req2RemoteId = uniseerrDb
        .getMediaRequestById(req2Id)!
        .remoteRequestId!;
    await inkarrApp.webhookDispatcher.dispatch(
      FulfillmentWebhookEvent(
        instanceId: inkarrInstanceId,
        remoteRequestId: req2RemoteId,
        uniseerrRequestId: req2Id,
        status: 'completed',
        progressPercent: 100,
        stage: 'completed',
        libraryExternalId: 'SHARED-1',
        isAdult: false,
      ),
    );
    expect(
      uniseerrDb.getMediaRequestById(req2Id)!.status,
      RequestStatus.available,
    );

    // 6. Real library sync populates derived capabilities from both live servers.
    final syncResp = await sendPortal(
      'POST',
      '/api/v1/library/sync',
      apiKey: adminKey,
      body: const <String, Object?>{},
    );
    expect(syncResp.statusCode, 200);
    final syncJson = jsonDecode(syncResp.body) as Map<String, Object?>;
    expect(syncJson['synced'], 6);

    // SFW user sees only the 4 SFW works (adult works hidden).
    final sfwLibResp = await sendPortal(
      'GET',
      '/api/v1/library',
      apiKey: sfwKey,
    );
    expect(sfwLibResp.statusCode, 200);
    final sfwItems =
        ((jsonDecode(sfwLibResp.body) as Map<String, Object?>)['items']
                as List<Object?>)
            .cast<Map<String, Object?>>();
    expect(sfwItems, hasLength(4));
    final byId = <String, Map<String, Object?>>{
      for (final item in sfwItems) item['id'] as String: item,
    };
    expect(
      (byId['manga:prov-a:SHARED-1']!['capabilities']
          as Map<String, Object?>)['hydrate'],
      isTrue,
    );
    expect(byId['audio:prov-a:SHARED-1']!['capabilities'], <String, Object?>{
      'generateSubtitles': true,
      'lrcToggle': true,
      'extrasGallery': true,
    });

    // 7. Colliding externalId disambiguation on Inkarr hydrate updates ONLY prov-a CBZ.
    final hydrateResp = await sendPortal(
      'POST',
      '/api/v1/library/${Uri.encodeComponent('manga:prov-a:SHARED-1')}/hydrate',
      apiKey: sfwKey,
      body: const <String, Object?>{'anilistId': 888},
    );
    expect(hydrateResp.statusCode, 200);
    expect(
      (await inspectCbzFile(sharedInkarrA.cbzFile)).comicInfo?.title,
      'Hydrated Provider A',
    );
    expect(
      (await inspectCbzFile(sharedInkarrB.cbzFile)).comicInfo?.title,
      'Inkarr Shared B',
    );

    // 8. Real UniSeerr -> Phonarr subtitles, LRC mode toggle, and nested extras proxy.
    final subsResp = await sendPortal(
      'POST',
      '/api/v1/library/${Uri.encodeComponent('audio:prov-a:SHARED-1')}/subtitles',
      apiKey: sfwKey,
      body: const <String, Object?>{},
    );
    expect(subsResp.statusCode, 200);
    expect(
      keigoCalls.any(
        (call) =>
            call.path == '/api/v1/jobs' &&
            call.body['external_id'] == 'SHARED-1' &&
            (call.body['target_path'] as String).endsWith('work-a'),
      ),
      isTrue,
    );

    final lrcEnResp = await sendPortal(
      'POST',
      '/api/v1/library/${Uri.encodeComponent('audio:prov-a:SHARED-1')}/lrc',
      apiKey: sfwKey,
      body: const <String, Object?>{'mode': 'en'},
    );
    expect(lrcEnResp.statusCode, 200);
    expect(
      phonarrApp.database.works.findByKey('prov-a', 'SHARED-1')!.lrcMode,
      'en-only',
    );
    expect(
      phonarrApp.database.works.findByKey('prov-b', 'SHARED-1')!.lrcMode,
      isNull,
    );
    final lrcBiResp = await sendPortal(
      'POST',
      '/api/v1/library/${Uri.encodeComponent('audio:prov-a:SHARED-1')}/lrc',
      apiKey: sfwKey,
      body: const <String, Object?>{'lrcMode': 'bilingual'},
    );
    expect(lrcBiResp.statusCode, 200);
    expect(
      phonarrApp.database.works.findByKey('prov-a', 'SHARED-1')!.lrcMode,
      'bilingual',
    );

    final extrasListResp = await sendPortal(
      'GET',
      '/api/v1/library/${Uri.encodeComponent('audio:prov-a:SHARED-1')}/extras',
      apiKey: sfwKey,
    );
    expect(extrasListResp.statusCode, 200);
    final extraEntries =
        ((jsonDecode(extrasListResp.body) as Map<String, Object?>)['items']
                as List<Object?>)
            .cast<Map<String, Object?>>();
    expect(extraEntries.map((entry) => entry['id']), <String>[
      'booklet/01.jpg',
      'notes.svg',
    ]);

    final jpgResp = await sendPortal(
      'GET',
      '/api/v1/library/${Uri.encodeComponent('audio:prov-a:SHARED-1')}/extras/file?id=booklet%2F01.jpg',
      apiKey: sfwKey,
    );
    expect(jpgResp.statusCode, 200);
    expect(jpgResp.headers['content-type'], 'image/jpeg');
    expect(jpgResp.headers['content-disposition'], 'inline; filename="01.jpg"');
    expect(
      jpgResp.headers['content-security-policy'],
      sandboxAssetContentSecurityPolicy,
    );
    expect(jpgResp.bodyBytes, minimalJpegBytes);

    final svgResp = await sendPortal(
      'GET',
      '/api/v1/library/${Uri.encodeComponent('audio:prov-a:SHARED-1')}/extras/file?id=notes.svg',
      apiKey: sfwKey,
    );
    expect(svgResp.statusCode, 200);
    expect(svgResp.headers['content-type'], 'application/octet-stream');
    expect(
      svgResp.headers['content-disposition'],
      'attachment; filename="notes.svg"',
    );
    expect(svgResp.headers['x-content-type-options'], 'nosniff');

    // 9. AdultPolicy isolation across library, actions, and extras on real apps.
    for (final (method, targetPath) in <(String, String)>[
      ('POST', '/api/v1/library/manga/prov-a/ADULT-M-1/actions/hydrate'),
      ('POST', '/api/v1/library/audio/prov-a/ADULT-A-1/actions/subtitles'),
      ('GET', '/api/v1/library/audio/prov-a/ADULT-A-1/extras'),
      (
        'GET',
        '/api/v1/library/audio/prov-a/ADULT-A-1/extras/file?id=booklet%2Fsecret.jpg',
      ),
    ]) {
      final denied = await sendPortal(
        method,
        targetPath,
        apiKey: sfwKey,
        body: method == 'POST' ? const <String, Object?>{} : null,
      );
      expect(denied.statusCode, 403, reason: 'Expected 403 for $targetPath');
    }

    final adultExtras = await sendPortal(
      'GET',
      '/api/v1/library/audio/prov-a/ADULT-A-1/extras',
      apiKey: adultKey,
    );
    expect(adultExtras.statusCode, 200);
  });

  test('PortalScheduler fallback polling resolves request without webhooks over real loopback HTTP', () async {
    final now = integrationFixedNow;
    const apiKey = 'inkarr-poll-key';
    const instanceId = 'inkarr-no-webhook';

    final uniseerrConfigDir = Directory(path.join(tempDir.path, 'u-poll'))
      ..createSync(recursive: true);
    final inkarrConfigDir = Directory(path.join(tempDir.path, 'i-poll'))
      ..createSync(recursive: true);
    final inkarrDataDir = Directory(path.join(tempDir.path, 'i-poll-data'));

    final uniseerrApp = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: uniseerrConfigDir.path,
        allowAdultContent: false,
        anilistEnabled: false,
      ),
      passwordHasher: const FastTestPasswordHasher(),
      clock: () => now,
    );
    addTearDown(uniseerrApp.close);
    final uniseerrServer = await startLoopbackServer(uniseerrApp.handler);

    final inkarrApp = InkarrApp.create(
      config: InkarrConfig(
        configDir: inkarrConfigDir.path,
        dataDir: inkarrDataDir.path,
        mangaDir: path.join(inkarrDataDir.path, 'media', 'manga'),
        doujinshiDir: path.join(inkarrDataDir.path, 'doujinshi'),
        apiKey: apiKey,
        webhookUrl: null,
      ),
      clock: () => now,
    );
    addTearDown(inkarrApp.close);
    final inkarrServer = await startLoopbackServer(inkarrApp.handler);

    final user = uniseerrApp.database.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
      now: now,
    );
    final userKey =
        uniseerrApp.authService.createPersonalApiKey(
              user: user,
              name: 'poll-key',
            )['key']!
            as String;
    uniseerrApp.database.createInstance(
      id: instanceId,
      kind: ServiceInstanceKind.inkarr,
      name: 'No-Webhook Inkarr',
      baseUrl: inkarrServer.baseUrl,
      apiKey: apiKey,
      mediaTypes: const <MediaType>[MediaType.manga],
      now: now,
    );

    final client = http.Client();
    addTearDown(client.close);
    final createResp = await client.post(
      Uri.parse('${uniseerrServer.baseUrl}/api/v1/requests'),
      headers: <String, String>{
        'x-api-key': userKey,
        'content-type': 'application/json',
      },
      body: jsonEncode(const <String, Object?>{
        'mediaType': 'manga',
        'providerId': 'prov-a',
        'externalId': 'POLL-1',
        'title': 'Polled Manga',
        'isAdult': false,
      }),
    );
    expect(createResp.statusCode, 201);
    final reqId = int.parse(
      (jsonDecode(createResp.body) as Map<String, Object?>)['id'] as String,
    );
    final remoteId = uniseerrApp.database
        .getMediaRequestById(reqId)!
        .remoteRequestId!;

    final polledSource = Directory(path.join(tempDir.path, 'poll-src'));
    await polledSource.create(recursive: true);
    await File(path.join(polledSource.path, '0001.jpg'))
        .writeAsBytes(minimalJpegBytes);
    await inkarrApp.libraryService.packageAndRecord(
      CbzPackageRequest(
        providerId: 'prov-a',
        externalId: 'POLL-1',
        title: 'Polled Manga',
        isAdult: false,
        isOneshot: true,
        sourceDirectory: polledSource,
      ),
    );

    inkarrApp.database.requests.updateProgress(
      remoteRequestId: remoteId,
      status: 'completed',
      progressPercent: 100,
      stage: 'completed',
      message: 'Done without webhook.',
      libraryExternalId: 'POLL-1',
    );

    await uniseerrApp.portalScheduler.runRequestPollTick();
    expect(
      uniseerrApp.database.getMediaRequestById(reqId)!.status,
      RequestStatus.available,
    );
    final syncedItem = uniseerrApp.database.getLibraryItem(
      CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'prov-a',
        externalId: 'POLL-1',
      ),
    );
    expect(syncedItem, isNotNull);
    expect(
      (syncedItem!.capabilitiesState['capabilities'] as Map)['hydrate'],
      isTrue,
    );
  });
}
