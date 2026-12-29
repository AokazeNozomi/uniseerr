import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkarr/inkarr.dart' as inkarr;
import 'package:path/path.dart' as path;
import 'package:phonarr/phonarr.dart' as phonarr;
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr/uniseerr.dart';
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = createIntegrationTempDir('cross_app_');
  });

  test('X-Api-Key is restricted to Fulfillment status and request routes without releaseOverride', () async {
    final now = integrationFixedNow;
    const inkarrApiKey = 'inkarr-loopback-key';
    const phonarrApiKey = 'phonarr-loopback-key';

    final inkarrConfigDir = Directory(path.join(tempDir.path, 'ak-inkarr'));
    final inkarrDataDir = Directory(path.join(tempDir.path, 'ak-inkarr-data'));
    final phonarrConfigDir = Directory(path.join(tempDir.path, 'ak-phonarr'));
    final phonarrDataDir = Directory(
      path.join(tempDir.path, 'ak-phonarr-data'),
    );

    final inkarrApp = inkarr.InkarrApp.create(
      config: inkarr.InkarrConfig(
        configDir: inkarrConfigDir.path,
        dataDir: inkarrDataDir.path,
        mangaDir: path.join(inkarrDataDir.path, 'media', 'manga'),
        doujinshiDir: path.join(inkarrDataDir.path, 'doujinshi'),
        apiKey: inkarrApiKey,
      ),
      clock: () => now,
    );
    addTearDown(inkarrApp.close);
    final inkarrServer = await startLoopbackServer(inkarrApp.handler);

    final phonarrApp = phonarr.PhonarrApp.create(
      config: phonarr.PhonarrConfig(
        configDir: phonarrConfigDir.path,
        dataDir: phonarrDataDir.path,
        asmrDir: path.join(phonarrDataDir.path, 'media', 'asmr'),
        doujinshiDir: path.join(phonarrDataDir.path, 'doujinshi'),
        apiKey: phonarrApiKey,
      ),
      clock: () => now,
    );
    addTearDown(phonarrApp.close);
    final phonarrServer = await startLoopbackServer(phonarrApp.handler);

    final httpClient = http.Client();
    addTearDown(httpClient.close);

    const deniedPaths = <String>[
      '/api/v1/catalog/browse',
      '/api/v1/releases/search',
      '/api/v1/library',
      '/api/v1/extensions',
      '/api/v1/settings',
      '/api/v1/system/summary',
      '/api-docs',
    ];

    for (final target in <(String, String, String)>[
      ('Inkarr', inkarrServer.baseUrl, inkarrApiKey),
      ('Phonarr', phonarrServer.baseUrl, phonarrApiKey),
    ]) {
      final (name, baseUrl, apiKey) = target;
      final statusResp = await httpClient.get(
        Uri.parse('$baseUrl/api/v1/system/status'),
        headers: <String, String>{'x-api-key': apiKey},
      );
      expect(
        statusResp.statusCode,
        200,
        reason: '$name status should allow X-Api-Key',
      );

      for (final deniedPath in deniedPaths) {
        final deniedResp = await httpClient.get(
          Uri.parse('$baseUrl$deniedPath'),
          headers: <String, String>{'x-api-key': apiKey},
        );
        expect(
          deniedResp.statusCode,
          403,
          reason: '$name $deniedPath must deny X-Api-Key',
        );
      }

      final overrideResp = await httpClient.post(
        Uri.parse('$baseUrl/api/v1/requests'),
        headers: <String, String>{
          'x-api-key': apiKey,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{
          'externalId': 'OVERRIDE-1',
          'title': 'Blocked Override',
          'requestedBy': 'uniseerr',
          'releaseOverride': <String, Object?>{'guid': 'g-1', 'indexerId': 1},
        }),
      );
      expect(
        overrideResp.statusCode,
        403,
        reason:
            '$name POST /api/v1/requests with releaseOverride must deny X-Api-Key',
      );
    }
  });

  test('UniSeerr dispatches minimal Fulfillment payloads with independent resolution and opt-in KeigoSub over real loopback HTTP', () async {
    final now = integrationFixedNow;
    const inkarrApiKey = 'inkarr-loopback-key';
    const inkarrWebhookSecret = 'inkarr-loopback-webhook-secret';
    const phonarrApiKey = 'phonarr-loopback-key';
    const phonarrWebhookSecret = 'phonarr-loopback-webhook-secret';
    const inkarrInstanceId = 'inkarr-loopback';
    const phonarrInstanceId = 'phonarr-loopback';

    final uniseerrConfigDir = Directory(path.join(tempDir.path, 'uniseerr'))
      ..createSync(recursive: true);
    final inkarrConfigDir = Directory(path.join(tempDir.path, 'inkarr'));
    final inkarrDataDir = Directory(path.join(tempDir.path, 'inkarr-data'));
    final inkarrExtDir = Directory(
      path.join(inkarrConfigDir.path, 'extensions'),
    )..createSync(recursive: true);
    final phonarrConfigDir = Directory(path.join(tempDir.path, 'phonarr'));
    final phonarrDataDir = Directory(path.join(tempDir.path, 'phonarr-data'));
    final phonarrExtDir = Directory(
      path.join(phonarrConfigDir.path, 'extensions'),
    )..createSync(recursive: true);

    // 1. Start real UniSeerr loopback server.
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

    final admin = uniseerrDb.users.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
      allowAdult: true,
      now: now,
    );
    final user = uniseerrDb.users.createUser(
      username: 'reader',
      displayName: 'Reader',
      role: UserRole.user,
      allowAdult: false,
      autoApprove: true,
      now: now,
    );
    final userKey =
        uniseerrApp.authService.createPersonalApiKey(
              user: user,
              name: 'user-key',
            )['key']!
            as String;
    expect(admin.role, UserRole.admin);

    // 2. Start real Inkarr loopback server with spy wrapper to inspect raw payloads.
    final inkarrCapturedPayloads = <Map<String, Object?>>[];
    final inkarrKeigoCalls = <Map<String, Object?>>[];
    final inkarrBundleBytes = utf8.encode('inkarr-test-bundle');
    final inkarrBundleSha = sha256Hex('inkarr-test-bundle');
    final inkarrBundleFile = File(path.join(inkarrExtDir.path, 'manga.zip'))
      ..writeAsBytesSync(inkarrBundleBytes);

    final inkarrApp = inkarr.InkarrApp.create(
      config: inkarr.InkarrConfig(
        configDir: inkarrConfigDir.path,
        dataDir: inkarrDataDir.path,
        mangaDir: path.join(inkarrDataDir.path, 'media', 'manga'),
        doujinshiDir: path.join(inkarrDataDir.path, 'doujinshi'),
        apiKey: inkarrApiKey,
        runnerUrl: 'http://inkarr-runner.invalid:8093',
        runnerToken: 'inkarr-runner-token',
        keigosubUrl: 'http://keigosub.invalid:8000',
        keigosubApiKey: 'keigosub-test-key',
        webhookUrl:
            '${uniseerrServer.baseUrl}/api/v1/webhooks/fulfillment/$inkarrInstanceId',
        webhookSecret: inkarrWebhookSecret,
        webhookInstanceId: inkarrInstanceId,
        anilistEnabled: false,
      ),
      clock: () => now,
      keigoSubHttpClient: MockClient((request) async {
        final body = (jsonDecode(request.body) as Map).cast<String, Object?>();
        inkarrKeigoCalls.add(body);
        return http.Response(
          jsonEncode(<String, Object?>{'job_id': 'ks-m-1', 'status': 'queued'}),
          202,
        );
      }),
      runnerHttpClient: MockClient((request) async {
        if (request.url.path == '/rpc/v1/artifacts/stage') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'stagedId': 'inkarr-st-1',
              'sha256': inkarrBundleSha,
              'sizeBytes': inkarrBundleBytes.length,
            }),
            200,
          );
        }
        if (request.url.path == '/rpc/v1/sessions/item') {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          final extId = body['externalId'] as String;
          return http.Response(
            jsonEncode(<String, Object?>{
              'detail': <String, Object?>{
                'providerId': 'inkarr-manga-ext',
                'externalId': extId,
                'title': 'Resolved Manga $extId',
                'creators': const <String>['Author One'],
                'tags': const <String>['action'],
                'contentRating': 'safe',
                'metrics': const <String, Object?>{},
              },
              'chapters': const <Map<String, Object?>>[
                <String, Object?>{
                  'chapterId': 'ch-1',
                  'sourceOrder': 1,
                  'title': 'Chapter 1',
                },
              ],
            }),
            200,
          );
        }
        if (request.url.path == '/rpc/v1/sessions/pages') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'pages': <Map<String, Object?>>[
                <String, Object?>{
                  'index': 0,
                  'base64Data': base64Encode(minimalJpegBytes),
                },
              ],
            }),
            200,
          );
        }
        if (request.method == 'DELETE' &&
            request.url.path.startsWith('/rpc/v1/artifacts/')) {
          return http.Response('', 204);
        }
        return http.Response('unexpected ${request.url.path}', 404);
      }),
    );
    addTearDown(inkarrApp.close);
    inkarrApp.database.extensions.upsertRepository(
      inkarr.ExtensionRepository(
        id: 'repo-m',
        name: 'Manga Repo',
        ecosystem: inkarr.ExtensionEcosystem.aidoku,
        indexUrl: 'https://comics.example.org/index.json',
        enabled: true,
        createdAt: formatSqliteUtcTimestamp(now),
      ),
    );
    inkarrApp.database.extensions.upsertDiscoveredExtension(
      repoId: 'repo-m',
      entry: inkarr.DiscoveredExtensionInput(
        id: 'inkarr-manga-ext',
        ecosystem: inkarr.ExtensionEcosystem.aidoku,
        name: 'Manga Ext',
        version: '1.0.0',
        downloadUrl: 'https://comics.example.org/ext.zip',
        sha256: inkarrBundleSha,
        languages: const <String>['ja'],
        contentRating: 'safe',
        allowedHosts: const <String>['comics.example.org'],
      ),
    );
    inkarrApp.database.extensions.setInstalledArtifact(
      id: 'inkarr-manga-ext',
      artifactPath: inkarrBundleFile.path,
    );
    inkarrApp.database.extensions.approveExtension(
      'inkarr-manga-ext',
      inkarrBundleSha,
      expectedArtifactPath: inkarrBundleFile.path,
    );

    final inkarrServer = await startLoopbackServer((
      shelf.Request request,
    ) async {
      if (request.method == 'POST' && request.url.path == 'api/v1/requests') {
        final rawBody = await request.readAsString();
        inkarrCapturedPayloads.add(
          (jsonDecode(rawBody) as Map).cast<String, Object?>(),
        );
        final forwarded = request.change(body: rawBody);
        return inkarrApp.handler(forwarded);
      }
      return inkarrApp.handler(request);
    });

    // 3. Start real Phonarr loopback server with spy wrapper to inspect raw payloads.
    final phonarrCapturedPayloads = <Map<String, Object?>>[];
    final phonarrKeigoCalls = <Map<String, Object?>>[];
    final phonarrBundleBytes = utf8.encode('phonarr-test-bundle');
    final phonarrBundleSha = sha256Hex('phonarr-test-bundle');
    final phonarrBundleFile = File(path.join(phonarrExtDir.path, 'audio.px'))
      ..writeAsBytesSync(phonarrBundleBytes);

    final phonarrApp = phonarr.PhonarrApp.create(
      config: phonarr.PhonarrConfig(
        configDir: phonarrConfigDir.path,
        dataDir: phonarrDataDir.path,
        asmrDir: path.join(phonarrDataDir.path, 'media', 'asmr'),
        doujinshiDir: path.join(phonarrDataDir.path, 'doujinshi'),
        apiKey: phonarrApiKey,
        runnerUrl: 'http://phonarr-runner.invalid:8091',
        runnerToken: 'phonarr-runner-token',
        keigosubUrl: 'http://keigosub.invalid:8000',
        keigosubApiKey: 'keigosub-test-key',
        webhookUrl:
            '${uniseerrServer.baseUrl}/api/v1/webhooks/fulfillment/$phonarrInstanceId',
        webhookSecret: phonarrWebhookSecret,
        webhookInstanceId: phonarrInstanceId,
      ),
      clock: () => now,
      commandRunner: (executable, arguments) async {
        if (executable == 'ffmpeg') {
          await File(arguments.last).writeAsBytes(const <int>[1, 2, 3]);
        }
        return ProcessResult(0, 0, '', '');
      },
      keigoSubHttpClient: MockClient((request) async {
        final body = (jsonDecode(request.body) as Map).cast<String, Object?>();
        phonarrKeigoCalls.add(body);
        return http.Response(
          jsonEncode(<String, Object?>{'job_id': 'ks-a-1', 'status': 'queued'}),
          202,
        );
      }),
      runnerHttpClient: MockClient((request) async {
        if (request.url.path == '/rpc/v1/artifacts/stage') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'stagedId': 'phonarr-st-1',
              'sha256': phonarrBundleSha,
              'sizeBytes': phonarrBundleBytes.length,
            }),
            200,
          );
        }
        if (request.url.path == '/rpc/v1/sessions/download_plan') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'kind': 'file_tree',
              'files': const <Map<String, Object?>>[
                <String, Object?>{
                  'relativePath': '01.mp3',
                  'url': 'https://voice.example.org/files/01.mp3',
                },
              ],
            }),
            200,
          );
        }
        if (request.url.path == '/rpc/v1/media/stream') {
          final payload = List<int>.filled(8, 7);
          return http.Response.bytes(
            <int>[
              ...encodeMediaStreamDataFrame(payload),
              ...encodeMediaStreamEndFrame(payload.length),
            ],
            200,
            headers: <String, String>{
              'content-type': 'application/octet-stream',
              'x-media-content-type': 'audio/mpeg',
              mediaStreamFramingHeader: mediaStreamFramingVersion,
              mediaStreamContentLengthHeader: '${payload.length}',
            },
          );
        }
        if (request.method == 'DELETE' &&
            request.url.path.startsWith('/rpc/v1/artifacts/')) {
          return http.Response('', 204);
        }
        return http.Response('unexpected ${request.url.path}', 404);
      }),
    );
    addTearDown(phonarrApp.close);
    phonarrApp.database.extensions.upsertDiscoveredExtension(
      id: 'phonarr-audio-ext',
      repoId: 'repo-a',
      name: 'Audio Ext',
      version: '1.0.0',
      downloadUrl: 'https://voice.example.org/ext.px',
      sha256: phonarrBundleSha,
      allowedHosts: const <String>['voice.example.org'],
      jpProxyPolicy: phonarr.JpProxyPolicy.never,
      contentRating: 'safe',
      capabilities: const <String>['download'],
    );
    phonarrApp.database.extensions.setArtifactPath(
      'phonarr-audio-ext',
      phonarrBundleFile.path,
    );
    phonarrApp.database.extensions.approveExtension(
      'phonarr-audio-ext',
      phonarrBundleSha,
    );

    final phonarrServer = await startLoopbackServer((
      shelf.Request request,
    ) async {
      if (request.method == 'POST' && request.url.path == 'api/v1/requests') {
        final rawBody = await request.readAsString();
        phonarrCapturedPayloads.add(
          (jsonDecode(rawBody) as Map).cast<String, Object?>(),
        );
        final forwarded = request.change(body: rawBody);
        return phonarrApp.handler(forwarded);
      }
      return phonarrApp.handler(request);
    });

    // 4. Register real Inkarr and Phonarr instances inside UniSeerr.
    uniseerrDb.instances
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

    Future<http.Response> createPortalRequest(Map<String, Object?> body) =>
        httpClient.post(
          Uri.parse('${uniseerrServer.baseUrl}/api/v1/requests'),
          headers: <String, String>{
            'x-api-key': userKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(body),
        );

    // 5. Audio request with sourceUrl + translate: true (providerId intentionally differs).
    final audioOnResp = await createPortalRequest(const <String, Object?>{
      'mediaType': 'audio',
      'providerId': 'uniseerr-meta-audio',
      'externalId': 'RJ01000011',
      'sourceUrl': 'https://voice.example.org/work/RJ01000011',
      'title': 'Translated Voicework',
      'isAdult': false,
      'translate': true,
      'coverUrl': '/api/v1/covers/audio/uniseerr-meta-audio/RJ01000011',
      'note': 'do not forward',
      'releaseId': 'rel-should-drop',
      'releaseOverride': <String, Object?>{'guid': 'g', 'indexerId': 1},
    });
    expect(audioOnResp.statusCode, 201);
    final audioPayload = phonarrCapturedPayloads.single;
    expect(
      audioPayload['sourceUrl'],
      'https://voice.example.org/work/RJ01000011',
    );
    expect(audioPayload['translate'], isTrue);
    expect(audioPayload.containsKey('coverUrl'), isFalse);
    expect(audioPayload.containsKey('note'), isFalse);
    expect(audioPayload.containsKey('releaseId'), isFalse);
    expect(audioPayload.containsKey('releaseOverride'), isFalse);

    final audioOnJson = jsonDecode(audioOnResp.body) as Map<String, Object?>;
    final audioOnId = int.parse(audioOnJson['id'] as String);
    expect(await phonarrApp.jobWorker.processNextAvailable(now: now), isTrue);
    final phonarrReq1 = phonarrApp.database.requests.listRecent().first;
    expect(
      phonarrApp.database.works.findByKey('uniseerr-meta-audio', 'RJ01000011'),
      isNotNull,
      reason:
          'status=${phonarrReq1.status} stage=${phonarrReq1.stage} error=${phonarrReq1.error}',
    );
    expect(phonarrKeigoCalls, hasLength(1));
    expect(phonarrKeigoCalls.single['source'], 'phonarr');
    expect(phonarrKeigoCalls.single['external_id'], 'RJ01000011');
    expect(
      uniseerrDb.requests.getMediaRequestById(audioOnId)!.status,
      RequestStatus.available,
      reason:
          'Phonarr WebhookDispatcher must deliver signed callback to UniSeerr',
    );

    // Audio request with translate: false skips KeigoSub.
    final audioOffResp = await createPortalRequest(const <String, Object?>{
      'mediaType': 'audio',
      'providerId': 'uniseerr-meta-audio',
      'externalId': 'RJ01000012',
      'sourceUrl': 'https://voice.example.org/work/RJ01000012',
      'title': 'Untranslated Voicework',
      'isAdult': false,
      'translate': false,
    });
    expect(audioOffResp.statusCode, 201);
    expect(await phonarrApp.jobWorker.processNextAvailable(), isTrue);
    expect(
      phonarrApp.database.works.findByKey('uniseerr-meta-audio', 'RJ01000012'),
      isNotNull,
    );
    expect(phonarrKeigoCalls, hasLength(1));

    // 6. Manga request with sourceUrl + translate: true (providerId intentionally differs).
    final mangaOnResp = await createPortalRequest(const <String, Object?>{
      'mediaType': 'manga',
      'providerId': 'uniseerr-meta-manga',
      'externalId': 'MANGA-KS-1',
      'sourceUrl': 'https://comics.example.org/series/MANGA-KS-1',
      'title': 'Translated Manga',
      'isAdult': false,
      'translate': true,
      'coverUrl': '/api/v1/covers/manga/uniseerr-meta-manga/MANGA-KS-1',
      'note': 'do not forward',
      'releaseId': 'rel-should-drop',
      'releaseOverride': <String, Object?>{'guid': 'g', 'indexerId': 2},
    });
    expect(mangaOnResp.statusCode, 201);
    final mangaPayload = inkarrCapturedPayloads.single;
    expect(
      mangaPayload['sourceUrl'],
      'https://comics.example.org/series/MANGA-KS-1',
    );
    expect(mangaPayload['translate'], isTrue);
    expect(mangaPayload.containsKey('coverUrl'), isFalse);
    expect(mangaPayload.containsKey('note'), isFalse);
    expect(mangaPayload.containsKey('releaseId'), isFalse);
    expect(mangaPayload.containsKey('releaseOverride'), isFalse);

    final mangaOnJson = jsonDecode(mangaOnResp.body) as Map<String, Object?>;
    final mangaOnId = int.parse(mangaOnJson['id'] as String);
    expect(await inkarrApp.jobWorker.processNextAvailable(now: now), isTrue);
    final inkarrReq1 = inkarrApp.database.requests.listRecent().first;
    expect(
      inkarrApp.database.works.findByKey('inkarr-manga-ext', 'MANGA-KS-1'),
      isNotNull,
      reason:
          'status=${inkarrReq1.status} stage=${inkarrReq1.stage} error=${inkarrReq1.error}',
    );
    expect(inkarrKeigoCalls, hasLength(1));
    expect(inkarrKeigoCalls.single['source'], 'inkarr');
    expect(inkarrKeigoCalls.single['external_id'], 'MANGA-KS-1');
    expect(
      uniseerrDb.requests.getMediaRequestById(mangaOnId)!.status,
      RequestStatus.available,
      reason:
          'Inkarr WebhookDispatcher must deliver signed callback to UniSeerr',
    );

    // Manga request with translate: false skips KeigoSub.
    final mangaOffResp = await createPortalRequest(const <String, Object?>{
      'mediaType': 'manga',
      'providerId': 'uniseerr-meta-manga',
      'externalId': 'MANGA-KS-2',
      'sourceUrl': 'https://comics.example.org/series/MANGA-KS-2',
      'title': 'Untranslated Manga',
      'isAdult': false,
      'translate': false,
    });
    expect(mangaOffResp.statusCode, 201);
    final mangaOffJson = jsonDecode(mangaOffResp.body) as Map<String, Object?>;
    final mangaOffId = int.parse(mangaOffJson['id'] as String);
    expect(await inkarrApp.jobWorker.processNextAvailable(now: now), isTrue);
    expect(
      inkarrApp.database.works.findByKey('inkarr-manga-ext', 'MANGA-KS-2'),
      isNotNull,
    );
    expect(inkarrKeigoCalls, hasLength(1));
    expect(
      uniseerrDb.requests.getMediaRequestById(mangaOffId)!.status,
      RequestStatus.available,
      reason:
          'Inkarr WebhookDispatcher must deliver signed callback to UniSeerr',
    );

    // 7. Signed webhook callback + cancel path over real loopback HTTP.
    final cancelCreated = jsonDecode(
      (await createPortalRequest(const <String, Object?>{
        'mediaType': 'manga',
        'providerId': 'uniseerr-meta-manga',
        'externalId': 'MANGA-CANCEL-1',
        'title': 'Cancelled Manga',
        'isAdult': false,
      })).body,
    ) as Map<String, Object?>;
    final cancelId = cancelCreated['id'] as String;
    final cancelRemoteId = uniseerrDb.requests
        .getMediaRequestById(int.parse(cancelId))!
        .remoteRequestId!;
    final cancelResp = await httpClient.post(
      Uri.parse('${uniseerrServer.baseUrl}/api/v1/requests/$cancelId/cancel'),
      headers: <String, String>{
        'x-api-key': userKey,
        'content-type': 'application/json',
      },
      body: '{}',
    );
    expect(cancelResp.statusCode, 200);
    expect(
      inkarrApp.database.requests.findById(cancelRemoteId)!.status,
      'cancelled',
    );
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

    final inkarrApp = inkarr.InkarrApp.create(
      config: inkarr.InkarrConfig(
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

    final user = uniseerrApp.database.users.createInitialAdmin(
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
    uniseerrApp.database.instances.createInstance(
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
    final remoteId = uniseerrApp.database.requests
        .getMediaRequestById(reqId)!
        .remoteRequestId!;

    final polledSource = Directory(path.join(tempDir.path, 'poll-src'));
    await polledSource.create(recursive: true);
    await File(path.join(polledSource.path, '0001.jpg'))
        .writeAsBytes(minimalJpegBytes);
    await inkarrApp.libraryService.packageAndRecord(
      inkarr.CbzPackageRequest(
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

    // Also verify FulfillmentJobStatus.isAdult propagation on polled completion.
    final adultMediaId = CanonicalMediaId(
      mediaType: MediaType.manga,
      providerId: 'prov-a',
      externalId: 'POLL-ADULT-1',
    );
    final adultLocalReq = uniseerrApp.database.requests.createMediaRequest(
      mediaId: adultMediaId,
      title: 'Adult Polled Manga',
      isAdult: false,
      status: RequestStatus.submitted,
      fulfillmentInstanceId: instanceId,
      remoteRequestId: 'rem-poll-adult-1',
      now: now,
    );
    inkarrApp.database.requests.insert(
      FulfillmentRequestRecord(
        remoteRequestId: 'rem-poll-adult-1',
        uniseerrRequestId: adultLocalReq.id,
        providerId: 'prov-a',
        externalId: 'POLL-ADULT-1',
        title: 'Adult Polled Manga',
        requestedBy: 'admin',
        status: 'completed',
        progressPercent: 100,
        stage: 'completed',
        message: 'Completed adult work.',
        libraryExternalId: 'POLL-ADULT-1',
        isAdult: true,
        createdAt: formatSqliteUtcTimestamp(now),
        updatedAt: formatSqliteUtcTimestamp(now),
      ),
    );

    await uniseerrApp.portalScheduler.runRequestPollTick();
    expect(
      uniseerrApp.database.requests.getMediaRequestById(reqId)!.status,
      RequestStatus.available,
    );
    expect(
      uniseerrApp.database.library.getLibraryItem(
        CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'prov-a',
          externalId: 'POLL-1',
        ),
      ),
      isNotNull,
    );
    final adultAfterPoll = uniseerrApp.database.requests.getMediaRequestById(
      adultLocalReq.id,
    )!;
    expect(adultAfterPoll.status, RequestStatus.available);
    expect(adultAfterPoll.isAdult, isTrue);
    expect(
      uniseerrApp.database.library.getLibraryItem(adultMediaId)!.isAdult,
      isTrue,
    );
  });
}
