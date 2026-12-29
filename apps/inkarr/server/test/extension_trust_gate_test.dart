import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkarr/inkarr.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = createPackageTestTempDir('inkarr_trust_test_');
  });

  test('enforces pending_approval -> approved -> digest_changed TrustGate with purge across ecosystems', () async {
    expect(ExtensionService.defaultMaxArtifactBytes, 32 * 1024 * 1024);
    final db = InkarrDatabase.inMemory();
    addTearDown(db.close);

    final bundleV1 = Uint8List.fromList(utf8.encode('aidoku-wasm-v1'));
    final shaV1 = sha256.convert(bundleV1).toString();
    final bundleV2 = Uint8List.fromList(utf8.encode('aidoku-wasm-v2'));
    final shaV2 = sha256.convert(bundleV2).toString();

    var activeVersion = 1;
    var serveCorrupted = false;

    final extensionHttp = MockClient((http.Request request) async {
      if (serveCorrupted) {
        return http.Response('tampered', 200);
      }
      return http.Response.bytes(activeVersion == 1 ? bundleV1 : bundleV2, 200);
    });

    final stagedCalls = <String>[];
    final deletedCalls = <String>[];
    final runnerHttp = MockClient((http.Request request) async {
      if (request.method == 'POST' &&
          request.url.path == '/rpc/v1/catalogs/fetch') {
        final sha = activeVersion == 1 ? shaV1 : shaV2;
        return http.Response(
          jsonEncode(<String, Object?>{
            'extensions': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'sample-manga',
                'ecosystem': 'aidoku',
                'name': 'Sample Manga',
                'version': '$activeVersion.0.0',
                'downloadUrl': './sample-v$activeVersion.aix',
                'sha256': sha,
                'languages': const <String>['en', 'ja'],
                'contentRating': 'safe',
                'apiFamily': 'aidoku-v1',
              },
            ],
          }),
          200,
        );
      }
      if (request.method == 'POST' &&
          request.url.path == '/rpc/v1/artifacts/stage') {
        final payload = jsonDecode(request.body) as Map<String, Object?>;
        stagedCalls.add(payload['expectedSha256'] as String);
        return http.Response(
          jsonEncode(<String, Object?>{
            'stagedId': 'staged-${stagedCalls.length}',
            'sha256': payload['expectedSha256'],
            'sizeBytes': bundleV1.length,
          }),
          200,
        );
      }
      if (request.method == 'DELETE' &&
          request.url.path.startsWith('/rpc/v1/artifacts/')) {
        deletedCalls.add(request.url.path);
        return http.Response('', 204);
      }
      return http.Response('unexpected', 404);
    });

    final runnerClient = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8093',
      token: 'runner-secret-token',
      httpClient: runnerHttp,
    );
    addTearDown(runnerClient.close);

    final service = ExtensionService(
      database: db,
      extensionsDirectory: Directory('${tempDir.path}/extensions'),
      runnerClient: runnerClient,
      publicHttpClient: extensionHttp,
    );
    addTearDown(service.close);

    final repo = service.addRepository(
      name: 'Community Aidoku',
      ecosystem: ExtensionEcosystem.aidoku,
      indexUrl: 'https://repo.example.com/repo/index.json',
    );
    final syncedV1 = await service.syncRepository(repo.id);
    expect(syncedV1.single.status, ExtensionStatus.pendingApproval);
    expect(syncedV1.single.ecosystem, ExtensionEcosystem.aidoku);
    expect(
      syncedV1.single.downloadUrl,
      'https://repo.example.com/repo/sample-v1.aix',
    );

    serveCorrupted = true;
    await expectLater(
      service.installExtension('sample-manga'),
      throwsA(isA<ConflictError>()),
    );
    serveCorrupted = false;

    final installedV1 = await service.installExtension('sample-manga');
    final v1FilePath = installedV1.artifactPath!;
    expect(await File(v1FilePath).exists(), isTrue);

    await expectLater(
      service.ensureApprovedAndStage('sample-manga'),
      throwsA(isA<ForbiddenError>()),
    );

    await expectLater(
      service.approveExtension('sample-manga', expectedSha256: shaV2),
      throwsA(isA<ConflictError>()),
    );

    final approvedV1 = await service.approveExtension(
      'sample-manga',
      expectedSha256: shaV1,
    );
    expect(approvedV1.status, ExtensionStatus.approved);
    expect(await service.ensureApprovedAndStage('sample-manga'), 'staged-1');

    // Digest change transitions to digest_changed and purges old artifact.
    activeVersion = 2;
    final syncedV2 = await service.syncRepository(repo.id);
    expect(syncedV2.single.status, ExtensionStatus.digestChanged);
    expect(syncedV2.single.artifactPath, isNull);
    expect(deletedCalls, contains('/rpc/v1/artifacts/staged-1'));
    expect(await File(v1FilePath).exists(), isFalse);
    await expectLater(
      service.ensureApprovedAndStage('sample-manga'),
      throwsA(isA<ForbiddenError>()),
    );

    final installedV2 = await service.installExtension('sample-manga');
    final v2FilePath = installedV2.artifactPath!;
    await service.approveExtension('sample-manga', expectedSha256: shaV2);
    expect(await service.ensureApprovedAndStage('sample-manga'), 'staged-2');

    // Disabling unstages from runner.
    final disabled = await service.disableExtension('sample-manga');
    expect(disabled.status, ExtensionStatus.disabled);
    expect(deletedCalls, contains('/rpc/v1/artifacts/staged-2'));

    // Repository deletion removes on-disk artifact.
    expect(await File(v2FilePath).exists(), isTrue);
    await service.deleteRepository(repo.id);
    expect(await File(v2FilePath).exists(), isFalse);
  });

  test('blocks cross-repo overwrites, on-disk TOCTOU tampering, and reserved hosts', () async {
    final db = InkarrDatabase.inMemory();
    addTearDown(db.close);

    final goodBundle = Uint8List.fromList(utf8.encode('good-paperback-bundle'));
    final goodSha = sha256.convert(goodBundle).toString();

    final runnerClient = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8093',
      token: 'runner-secret',
      httpClient: MockClient((http.Request request) async {
        final body = jsonDecode(request.body) as Map<String, Object?>;
        final indexUrl = body['repositoryUrl'] as String;
        if (indexUrl.contains('repo2')) {
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'pb-ext',
                  'ecosystem': 'paperback',
                  'name': 'Hijack Attempt',
                  'version': '9.9.9',
                  'downloadUrl': 'https://evil.example.com/hijack.zip',
                  'sha256': goodSha,
                },
              ],
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode(<String, Object?>{
            'extensions': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'pb-ext',
                'ecosystem': 'paperback',
                'name': 'Paperback Ext',
                'version': '1.0.0',
                'downloadUrl': 'https://repo.example.com/pb.zip',
                'sha256': goodSha,
              },
            ],
          }),
          200,
        );
      }),
    );
    addTearDown(runnerClient.close);

    final service = ExtensionService(
      database: db,
      extensionsDirectory: Directory('${tempDir.path}/extensions'),
      runnerClient: runnerClient,
      publicHttpClient: MockClient(
        (_) async => http.Response.bytes(goodBundle, 200),
      ),
    );
    addTearDown(service.close);

    for (final host in const <String>[
      'localhost',
      'prowlarr',
      'router.local',
      'svc.internal',
      'gw.home.arpa',
      '127.0.0.1',
    ]) {
      expect(
        () => service.addRepository(
          name: 'Bad',
          ecosystem: ExtensionEcosystem.tachi,
          indexUrl: 'https://$host/index.json',
        ),
        throwsA(isA<ValidationError>()),
      );
    }

    final repo1 = service.addRepository(
      name: 'Primary',
      ecosystem: ExtensionEcosystem.paperback,
      indexUrl: 'https://repo.example.com/repo1.json',
    );
    final repo2 = service.addRepository(
      name: 'Secondary',
      ecosystem: ExtensionEcosystem.paperback,
      indexUrl: 'https://other.example.com/repo2.json',
    );

    await service.syncRepository(repo1.id);
    final installed = await service.installExtension('pb-ext');

    await expectLater(
      service.syncRepository(repo2.id),
      throwsA(isA<ConflictError>()),
    );

    // Tamper on disk before approveExtension -> TOCTOU caught and transitions to digest_changed.
    await File(installed.artifactPath!).writeAsBytes(<int>[9, 9, 9]);
    await expectLater(
      service.approveExtension('pb-ext', expectedSha256: goodSha),
      throwsA(isA<ConflictError>()),
    );
    expect(
      db.extensions.getExtension('pb-ext')!.status,
      ExtensionStatus.digestChanged,
    );
  });

  test('withStagedExtension re-stages once after runner restart 404 and approve route enforces expectedSha256', () async {
    final db = InkarrDatabase.inMemory();
    final bundle = Uint8List.fromList(utf8.encode('mangayomi-js-source'));
    final sha = sha256.convert(bundle).toString();
    final extDir = Directory('${tempDir.path}/config/extensions');
    await extDir.create(recursive: true);
    final artifactFile = File('${extDir.path}/my-ext.js');
    await artifactFile.writeAsBytes(bundle);

    db.extensions.upsertDiscoveredExtension(
      repoId: 'repo-1',
      entry: DiscoveredExtensionInput(
        id: 'my-ext',
        ecosystem: ExtensionEcosystem.mangayomi,
        name: 'Mangayomi Ext',
        version: '1.0.0',
        downloadUrl: 'https://repo.example.com/my-ext.js',
        sha256: sha,
        languages: const <String>['en'],
        contentRating: 'safe',
      ),
    );
    db.extensions.setInstalledArtifact(
      id: 'my-ext',
      artifactPath: artifactFile.path,
    );

    var stageCount = 0;
    final usedStagedIds = <String>[];
    final app = InkarrApp.create(
      config: InkarrConfig(
        configDir: '${tempDir.path}/config',
        dataDir: '${tempDir.path}/data',
        mangaDir: '${tempDir.path}/data/media/manga',
        doujinshiDir: '${tempDir.path}/data/doujinshi',
        apiKey: 'test-api-key',
        runnerUrl: 'http://runner.internal:8093',
        runnerToken: 'runner-secret',
      ),
      database: db,
      runnerHttpClient: MockClient((http.Request request) async {
        if (request.url.path == '/rpc/v1/artifacts/stage') {
          stageCount += 1;
          return http.Response(
            jsonEncode(<String, Object?>{
              'stagedId': 'staged-$stageCount',
              'sha256': sha,
              'sizeBytes': bundle.length,
            }),
            200,
          );
        }
        if (request.url.path == '/rpc/v1/sessions/browse') {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          final stagedId = body['stagedId'] as String;
          usedStagedIds.add(stagedId);
          if (stagedId == 'staged-1') {
            return http.Response('{"error":"missing"}', 404);
          }
          return http.Response(
            jsonEncode(const <String, Object?>{
              'items': <Map<String, Object?>>[
                <String, Object?>{
                  'providerId': 'my-ext',
                  'externalId': 'm-1',
                  'title': 'Recovered Manga',
                  'creators': <String>[],
                  'tags': <String>[],
                  'contentRating': 'safe',
                  'metrics': <String, Object?>{},
                },
              ],
            }),
            200,
          );
        }
        return http.Response('unexpected', 404);
      }),
    );
    addTearDown(app.close);

    final sessionHeaders = issueTestSessionHeaders(db);
    // Missing expectedSha256 -> 400, wrong -> 409, matching -> 200.
    expect(
      (await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8092/api/v1/extensions/my-ext/approve'),
          headers: <String, String>{
            ...sessionHeaders,
            'content-type': 'application/json',
          },
          body: '{}',
        ),
      )).statusCode,
      400,
    );
    expect(
      (await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8092/api/v1/extensions/my-ext/approve'),
          headers: <String, String>{
            ...sessionHeaders,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{'expectedSha256': '0' * 64}),
        ),
      )).statusCode,
      409,
    );
    expect(
      (await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8092/api/v1/extensions/my-ext/approve'),
          headers: <String, String>{
            ...sessionHeaders,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{'expectedSha256': sha}),
        ),
      )).statusCode,
      200,
    );

    final page = await app.extensionService.withStagedExtension(
      'my-ext',
      (stagedId) => app.runnerClient.browse(stagedId: stagedId),
    );
    expect(stageCount, 2);
    expect(usedStagedIds, <String>['staged-1', 'staged-2']);
    expect(page.items.single.title, 'Recovered Manga');
  });

  test('re-fetches catalog before staging and after runner restart 404 for mangayomi extension', () async {
    final db = InkarrDatabase.inMemory();
    final bundle = Uint8List.fromList(utf8.encode('mangayomi-js-restart'));
    final sha = sha256.convert(bundle).toString();
    final extDir = Directory('${tempDir.path}/config_my/extensions');
    await extDir.create(recursive: true);
    final artifactFile = File('${extDir.path}/my-restart.js');
    await artifactFile.writeAsBytes(bundle);

    db.extensions.upsertRepository(
      ExtensionRepository(
        id: 'repo-my',
        name: 'Mangayomi Repo',
        ecosystem: ExtensionEcosystem.mangayomi,
        indexUrl: 'https://repo.example.com/mangayomi/index.json',
        enabled: true,
        createdAt: formatSqliteUtcTimestamp(fixedTestUtcNow),
      ),
    );
    db.extensions.upsertDiscoveredExtension(
      repoId: 'repo-my',
      entry: DiscoveredExtensionInput(
        id: 'my-restart',
        ecosystem: ExtensionEcosystem.mangayomi,
        name: 'Mangayomi Restart Ext',
        version: '1.0.0',
        downloadUrl: 'https://repo.example.com/mangayomi/my-restart.js',
        sha256: sha,
        languages: const <String>['en'],
        contentRating: 'safe',
      ),
    );
    db.extensions.setInstalledArtifact(
      id: 'my-restart',
      artifactPath: artifactFile.path,
    );
    db.extensions.approveExtension('my-restart', sha);

    final events = <String>[];
    var stageCount = 0;
    final runnerClient = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8093',
      token: 'runner-secret',
      httpClient: MockClient((http.Request request) async {
        if (request.url.path == '/rpc/v1/catalogs/fetch') {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          expect(body['ecosystem'], 'mangayomi');
          expect(
            body['repositoryUrl'],
            'https://repo.example.com/mangayomi/index.json',
          );
          events.add('catalog:fetch');
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'my-restart',
                  'ecosystem': 'mangayomi',
                  'name': 'Mangayomi Restart Ext',
                  'version': '1.0.0',
                  'downloadUrl':
                      'https://repo.example.com/mangayomi/my-restart.js',
                  'sha256': sha,
                },
              ],
            }),
            200,
          );
        }
        if (request.url.path == '/rpc/v1/artifacts/stage') {
          stageCount += 1;
          events.add('stage:$stageCount');
          return http.Response(
            jsonEncode(<String, Object?>{
              'stagedId': 'staged-$stageCount',
              'sha256': sha,
              'sizeBytes': bundle.length,
            }),
            200,
          );
        }
        if (request.url.path == '/rpc/v1/sessions/browse') {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          final stagedId = body['stagedId'] as String;
          events.add('browse:$stagedId');
          if (stagedId == 'staged-1') {
            return http.Response('{"error":"missing"}', 404);
          }
          return http.Response(
            jsonEncode(const <String, Object?>{
              'items': <Map<String, Object?>>[
                <String, Object?>{
                  'providerId': 'my-restart',
                  'externalId': 'm-42',
                  'title': 'Catalog Repopulated Manga',
                  'creators': <String>[],
                  'tags': <String>[],
                  'contentRating': 'safe',
                  'metrics': <String, Object?>{},
                },
              ],
            }),
            200,
          );
        }
        return http.Response('unexpected', 404);
      }),
    );
    addTearDown(runnerClient.close);

    final service = ExtensionService(
      database: db,
      extensionsDirectory: extDir,
      runnerClient: runnerClient,
      publicHttpClient: MockClient((_) async => http.Response('', 200)),
    );
    addTearDown(service.close);

    final page = await service.withStagedExtension(
      'my-restart',
      (stagedId) => runnerClient.browse(stagedId: stagedId),
    );
    expect(page.items.single.title, 'Catalog Repopulated Manga');
    expect(events, <String>[
      'catalog:fetch',
      'stage:1',
      'browse:staged-1',
      'catalog:fetch',
      'stage:2',
      'browse:staged-2',
    ]);
  });

  test('masks secret-like per-extension settings, preserves on redacted/partial updates, and registers with SecretRedactor', () async {
    final db = InkarrDatabase.inMemory();
    db.extensions.upsertDiscoveredExtension(
      repoId: 'repo-secret',
      entry: const DiscoveredExtensionInput(
        id: 'secret-ext',
        ecosystem: ExtensionEcosystem.aidoku,
        name: 'Secret Ext',
        version: '1.0.0',
        downloadUrl: 'https://repo.example.com/secret.aix',
        sha256:
            'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        languages: <String>['en'],
        contentRating: 'safe',
      ),
    );
    // Pre-existing stored secret should be registered during app startup.
    db.extensions.updateSettings('secret-ext', const <String, Object?>{
      'baseUrl': 'https://source.example.com',
      'authCookie': 'preexisting-cookie-value-999',
    });

    final redactor = SecretRedactor();
    final app = InkarrApp.create(
      config: InkarrConfig(
        configDir: '${tempDir.path}/config_secret',
        dataDir: '${tempDir.path}/data_secret',
        mangaDir: '${tempDir.path}/data_secret/media/manga',
        doujinshiDir: '${tempDir.path}/data_secret/doujinshi',
        apiKey: 'test-api-key',
      ),
      database: db,
      redactor: redactor,
    );
    addTearDown(app.close);

    expect(isSecretLikeSettingKey('sitePassword'), isTrue);
    expect(isSecretLikeSettingKey('api_key'), isTrue);
    expect(isSecretLikeSettingKey('apiKey'), isTrue);
    expect(isSecretLikeSettingKey('sessionToken'), isTrue);
    expect(isSecretLikeSettingKey('authCookie'), isTrue);
    expect(isSecretLikeSettingKey('clientSecret'), isTrue);
    expect(isSecretLikeSettingKey('baseUrl'), isFalse);

    expect(
      redactor.redactString('leak=preexisting-cookie-value-999'),
      isNot(contains('preexisting-cookie-value-999')),
    );

    final sessionHeaders = issueTestSessionHeaders(db);
    final putResponse = await app.handler(
      shelf.Request(
        'PUT',
        Uri.parse(
          'http://localhost:8092/api/v1/extensions/secret-ext/settings',
        ),
        headers: <String, String>{
          ...sessionHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{
          'password': 'super-secret-ext-password',
          'emptyToken': '',
        }),
      ),
    );
    expect(putResponse.statusCode, 200);
    final putBody = await putResponse.readAsString();
    expect(putBody, isNot(contains('super-secret-ext-password')));
    expect(putBody, isNot(contains('preexisting-cookie-value-999')));
    expect(
      redactor.redactString('leak=super-secret-ext-password'),
      isNot(contains('super-secret-ext-password')),
    );

    final listResponse = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8092/api/v1/extensions'),
        headers: sessionHeaders,
      ),
    );
    expect(listResponse.statusCode, 200);
    final listBody = await listResponse.readAsString();
    expect(listBody, isNot(contains('super-secret-ext-password')));
    expect(listBody, isNot(contains('preexisting-cookie-value-999')));
    final listJson = jsonDecode(listBody) as Map<String, Object?>;
    final settingsJson =
        ((listJson['items'] as List<Object?>).single
                as Map<String, Object?>)['settings']
            as Map<String, Object?>;
    expect(settingsJson['baseUrl'], 'https://source.example.com');
    expect(settingsJson['authCookie'], redactedSettingSentinel);
    expect(settingsJson['password'], redactedSettingSentinel);
    expect(settingsJson['emptyToken'], '');

    // Echoing redacted sentinel + partial update preserves stored secrets.
    final updateResponse = await app.handler(
      shelf.Request(
        'PUT',
        Uri.parse(
          'http://localhost:8092/api/v1/extensions/secret-ext/settings',
        ),
        headers: <String, String>{
          ...sessionHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{
          'baseUrl': 'https://updated.example.com',
          'password': redactedSettingSentinel,
        }),
      ),
    );
    expect(updateResponse.statusCode, 200);
    final stored = db.extensions.getExtension('secret-ext')!;
    expect(stored.settings['baseUrl'], 'https://updated.example.com');
    expect(stored.settings['password'], 'super-secret-ext-password');
    expect(stored.settings['authCookie'], 'preexisting-cookie-value-999');
  });

  test('version change on stable downloadUrl without catalog sha256 triggers digestChanged and clears artifact', () async {
    final db = InkarrDatabase.inMemory();
    addTearDown(db.close);

    final bundleV1 = Uint8List.fromList(utf8.encode('stable-url-v1'));
    final shaV1 = sha256.convert(bundleV1).toString();
    final extDir = Directory('${tempDir.path}/stable_url_ext');
    await extDir.create(recursive: true);

    var currentVersion = '1.0.0';
    final runnerClient = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8093',
      token: 'runner-secret',
      httpClient: MockClient((http.Request request) async {
        if (request.url.path == '/rpc/v1/catalogs/fetch') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'stable-ext',
                  'ecosystem': 'aidoku',
                  'name': 'Stable URL Ext',
                  'version': currentVersion,
                  'downloadUrl': 'https://repo.example.com/latest.aix',
                  'sha256': '',
                },
              ],
            }),
            200,
          );
        }
        return http.Response('unexpected', 404);
      }),
    );
    addTearDown(runnerClient.close);

    final service = ExtensionService(
      database: db,
      extensionsDirectory: extDir,
      runnerClient: runnerClient,
      publicHttpClient: MockClient(
        (_) async => http.Response.bytes(bundleV1, 200),
      ),
    );
    addTearDown(service.close);

    final repo = service.addRepository(
      name: 'No Digest Repo',
      ecosystem: ExtensionEcosystem.aidoku,
      indexUrl: 'https://repo.example.com/index.json',
    );
    await service.syncRepository(repo.id);
    final installed = await service.installExtension('stable-ext');
    final artifactPath = installed.artifactPath!;
    expect(await File(artifactPath).exists(), isTrue);
    final approved = await service.approveExtension(
      'stable-ext',
      expectedSha256: shaV1,
    );
    expect(approved.status, ExtensionStatus.approved);

    // Same version & same stable URL without digest stays approved.
    final resyncSame = await service.syncRepository(repo.id);
    expect(resyncSame.single.status, ExtensionStatus.approved);
    expect(resyncSame.single.sha256, shaV1);
    expect(resyncSame.single.artifactPath, artifactPath);

    // Version bump on the same stable URL without digest forces re-approval.
    currentVersion = '1.1.0';
    final resyncBump = await service.syncRepository(repo.id);
    expect(resyncBump.single.status, ExtensionStatus.digestChanged);
    expect(resyncBump.single.sha256, isEmpty);
    expect(resyncBump.single.artifactPath, isNull);
    expect(await File(artifactPath).exists(), isFalse);
    await expectLater(
      service.ensureApprovedAndStage('stable-ext'),
      throwsA(isA<ForbiddenError>()),
    );
  });

  test('preserves 403 trust_denied code for auto-restage and maps 409/415 runner errors', () async {
    final db = InkarrDatabase.inMemory();
    addTearDown(db.close);
    final bundle = Uint8List.fromList(utf8.encode('trust-restage-bundle'));
    final sha = sha256.convert(bundle).toString();
    final extDir = Directory('${tempDir.path}/trust_restage_ext');
    await extDir.create(recursive: true);
    final artifactFile = File('${extDir.path}/trust-ext.aix');
    await artifactFile.writeAsBytes(bundle);

    db.extensions.upsertDiscoveredExtension(
      repoId: 'repo-t',
      entry: DiscoveredExtensionInput(
        id: 'trust-ext',
        ecosystem: ExtensionEcosystem.aidoku,
        name: 'Trust Ext',
        version: '1.0.0',
        downloadUrl: 'https://repo.example.com/trust.aix',
        sha256: sha,
        languages: const <String>['en'],
        contentRating: 'safe',
      ),
    );
    db.extensions.setInstalledArtifact(
      id: 'trust-ext',
      artifactPath: artifactFile.path,
    );
    db.extensions.approveExtension('trust-ext', sha);

    var stageCount = 0;
    final runnerClient = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8093',
      token: 'runner-secret',
      httpClient: MockClient((http.Request request) async {
        if (request.url.path == '/rpc/v1/artifacts/stage') {
          stageCount += 1;
          return http.Response(
            jsonEncode(<String, Object?>{
              'stagedId': 'st-$stageCount',
              'sha256': sha,
              'sizeBytes': bundle.length,
            }),
            200,
          );
        }
        if (request.url.path == '/rpc/v1/sessions/browse') {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          if (body['stagedId'] == 'st-1') {
            return http.Response(
              jsonEncode(const <String, Object?>{
                'error': <String, Object?>{
                  'code': 'trust_denied',
                  'message': 'approval expired',
                },
              }),
              403,
            );
          }
          return http.Response(
            jsonEncode(const <String, Object?>{
              'items': <Object?>[],
              'hasMore': true,
            }),
            200,
          );
        }
        if (request.url.path == '/rpc/v1/sessions/search') {
          return http.Response(
            jsonEncode(const <String, Object?>{
              'error': <String, Object?>{
                'code': 'stale_ref',
                'message': 'conflict',
              },
            }),
            409,
          );
        }
        if (request.url.path == '/rpc/v1/sessions/item') {
          return http.Response(
            jsonEncode(const <String, Object?>{
              'error': <String, Object?>{
                'code': 'unsupported_api',
                'message': 'bad media type',
              },
            }),
            415,
          );
        }
        return http.Response('unexpected', 404);
      }),
    );
    addTearDown(runnerClient.close);

    final service = ExtensionService(
      database: db,
      extensionsDirectory: extDir,
      runnerClient: runnerClient,
      publicHttpClient: MockClient((_) async => http.Response('', 200)),
    );
    addTearDown(service.close);

    final page = await service.withStagedExtension(
      'trust-ext',
      (stagedId) => runnerClient.browse(stagedId: stagedId),
    );
    expect(stageCount, 2);
    expect(page.hasMore, isTrue);

    await expectLater(
      runnerClient.search(stagedId: 'st-2', query: 'x'),
      throwsA(
        isA<ConflictError>().having((error) => error.code, 'code', 'stale_ref'),
      ),
    );
    await expectLater(
      runnerClient.getItem(stagedId: 'st-2', externalId: 'item-1'),
      throwsA(
        isA<UnsupportedMediaTypeError>().having(
          (error) => error.code,
          'code',
          'unsupported_api',
        ),
      ),
    );
  });

  test('syncRepository rolls back all DB mutations and keeps prior artifacts on conflict or invalid entry', () async {
    final db = InkarrDatabase.inMemory();
    addTearDown(db.close);

    final bundleV1 = Uint8List.fromList(utf8.encode('atomic-sync-v1'));
    final shaV1 = sha256.convert(bundleV1).toString();
    final shaV2 = sha256.convert(utf8.encode('atomic-sync-v2')).toString();
    final extDir = Directory('${tempDir.path}/atomic_sync_ext');
    await extDir.create(recursive: true);

    var phase = 'initial';
    final runnerClient = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8093',
      token: 'runner-secret',
      httpClient: MockClient((http.Request request) async {
        final body = jsonDecode(request.body) as Map<String, Object?>;
        final repoUrl = body['repositoryUrl'] as String;
        if (repoUrl.contains('owner.json')) {
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'owned-ext',
                  'ecosystem': 'aidoku',
                  'name': 'Owned Ext',
                  'version': '1.0.0',
                  'downloadUrl': 'https://repo.example.com/owned.aix',
                  'sha256': shaV1,
                },
              ],
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode(<String, Object?>{
            'extensions': phase == 'invalid'
                ? <Map<String, Object?>>[
                    <String, Object?>{
                      'id': 'new-ext',
                      'ecosystem': 'aidoku',
                      'name': 'New Ext',
                      'version': '1.0.0',
                      'downloadUrl': 'https://other.example.com/new.aix',
                      'sha256': shaV2,
                    },
                    <String, Object?>{
                      'id': 'bad-ext',
                      'ecosystem': 'aidoku',
                      'name': 'Bad Ext',
                      'version': '1.0.0',
                      'downloadUrl': 'https://other.example.com/bad.aix',
                      'sha256': 'not-a-sha256',
                    },
                  ]
                : <Map<String, Object?>>[
                    <String, Object?>{
                      'id': 'new-ext',
                      'ecosystem': 'aidoku',
                      'name': 'New Ext',
                      'version': '1.0.0',
                      'downloadUrl': 'https://other.example.com/new.aix',
                      'sha256': shaV2,
                    },
                    <String, Object?>{
                      'id': 'owned-ext',
                      'ecosystem': 'aidoku',
                      'name': 'Hijack',
                      'version': '9.9.9',
                      'downloadUrl': 'https://other.example.com/hijack.aix',
                      'sha256': shaV2,
                    },
                  ],
          }),
          200,
        );
      }),
    );
    addTearDown(runnerClient.close);

    final service = ExtensionService(
      database: db,
      extensionsDirectory: extDir,
      runnerClient: runnerClient,
      publicHttpClient: MockClient(
        (_) async => http.Response.bytes(bundleV1, 200),
      ),
    );
    addTearDown(service.close);

    final ownerRepo = service.addRepository(
      name: 'Owner Repo',
      ecosystem: ExtensionEcosystem.aidoku,
      indexUrl: 'https://repo.example.com/owner.json',
    );
    final otherRepo = service.addRepository(
      name: 'Other Repo',
      ecosystem: ExtensionEcosystem.aidoku,
      indexUrl: 'https://other.example.com/other.json',
    );
    await service.syncRepository(ownerRepo.id);
    final installed = await service.installExtension('owned-ext');

    phase = 'invalid';
    await expectLater(
      service.syncRepository(otherRepo.id),
      throwsA(isA<ValidationError>()),
    );
    expect(db.extensions.getExtension('new-ext'), isNull);
    expect(db.extensions.getRepository(otherRepo.id)!.lastSyncedAt, isNull);

    phase = 'conflict';
    await expectLater(
      service.syncRepository(otherRepo.id),
      throwsA(isA<ConflictError>()),
    );
    expect(db.extensions.getExtension('new-ext'), isNull);
    expect(db.extensions.getExtension('owned-ext')!.repoId, ownerRepo.id);
    expect(await File(installed.artifactPath!).exists(), isTrue);
    expect(db.extensions.getRepository(otherRepo.id)!.lastSyncedAt, isNull);
  });

  test('syncRepositoryBatch throws NotFoundError when repository is deleted mid-sync', () async {
    final db = InkarrDatabase.inMemory();
    addTearDown(db.close);

    final bundle = Uint8List.fromList(utf8.encode('mid-sync-delete-bundle'));
    final sha = sha256.convert(bundle).toString();
    late final ExtensionService service;
    late final ExtensionRepository repo;

    final runnerClient = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8093',
      token: 'runner-secret',
      httpClient: MockClient((http.Request request) async {
        // Delete repository while fetchCatalog is in flight.
        db.extensions.deleteRepository(repo.id);
        return http.Response(
          jsonEncode(<String, Object?>{
            'extensions': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'orphan-candidate',
                'ecosystem': 'aidoku',
                'name': 'Orphan Candidate',
                'version': '1.0.0',
                'downloadUrl': 'https://repo.example.com/orphan.aix',
                'sha256': sha,
              },
            ],
          }),
          200,
        );
      }),
    );
    addTearDown(runnerClient.close);

    service = ExtensionService(
      database: db,
      extensionsDirectory: Directory('${tempDir.path}/mid_sync_ext'),
      runnerClient: runnerClient,
      publicHttpClient: MockClient(
        (_) async => http.Response.bytes(bundle, 200),
      ),
    );
    addTearDown(service.close);

    repo = service.addRepository(
      name: 'Ephemeral Repo',
      ecosystem: ExtensionEcosystem.aidoku,
      indexUrl: 'https://repo.example.com/ephemeral.json',
    );

    await expectLater(
      service.syncRepository(repo.id),
      throwsA(isA<NotFoundError>()),
    );
    expect(db.extensions.getExtension('orphan-candidate'), isNull);
    expect(db.extensions.listExtensions(), isEmpty);
  });

  test('redacts, preserves, and registers nested extension secrets using shared helpers', () async {
    final db = InkarrDatabase.inMemory();
    db.extensions.upsertDiscoveredExtension(
      repoId: 'repo-nested',
      entry: const DiscoveredExtensionInput(
        id: 'nested-secret-ext',
        ecosystem: ExtensionEcosystem.aidoku,
        name: 'Nested Secret Ext',
        version: '1.0.0',
        downloadUrl: 'https://repo.example.com/nested.aix',
        sha256:
            'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc',
        languages: <String>['en'],
        contentRating: 'safe',
      ),
    );
    db.extensions.updateSettings('nested-secret-ext', const <String, Object?>{
      'auth': <String, Object?>{
        'token': 'nested-existing-token-123',
        'username': 'reader-a',
      },
      'cookies': <String>['nested-cookie-456'],
    });

    final redactor = SecretRedactor();
    final app = InkarrApp.create(
      config: InkarrConfig(
        configDir: '${tempDir.path}/config_nested_secret',
        dataDir: '${tempDir.path}/data_nested_secret',
        mangaDir: '${tempDir.path}/data_nested_secret/media/manga',
        doujinshiDir: '${tempDir.path}/data_nested_secret/doujinshi',
        apiKey: 'test-api-key',
      ),
      database: db,
      redactor: redactor,
    );
    addTearDown(app.close);

    expect(
      redactor.redactString('t=nested-existing-token-123 c=nested-cookie-456'),
      isNot(contains('nested-existing-token-123')),
    );
    expect(
      redactor.redactString('c=nested-cookie-456'),
      isNot(contains('nested-cookie-456')),
    );

    final sessionHeaders = issueTestSessionHeaders(db);
    final putResponse = await app.handler(
      shelf.Request(
        'PUT',
        Uri.parse(
          'http://localhost:8092/api/v1/extensions/nested-secret-ext/settings',
        ),
        headers: <String, String>{
          ...sessionHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{
          'auth': <String, Object?>{
            'token': redactedSettingSentinel,
            'username': 'reader-b',
            'apiKey': 'nested-new-api-key-789',
          },
          'cookies': <String>[redactedSettingSentinel],
        }),
      ),
    );
    expect(putResponse.statusCode, 200);
    final putBody = await putResponse.readAsString();
    expect(putBody, isNot(contains('nested-existing-token-123')));
    expect(putBody, isNot(contains('nested-cookie-456')));
    expect(putBody, isNot(contains('nested-new-api-key-789')));

    final responseJson = jsonDecode(putBody) as Map<String, Object?>;
    final responseSettings = responseJson['settings'] as Map<String, Object?>;
    final responseAuth = responseSettings['auth'] as Map<String, Object?>;
    expect(responseAuth['token'], redactedSettingSentinel);
    expect(responseAuth['apiKey'], redactedSettingSentinel);
    expect(responseAuth['username'], 'reader-b');
    expect(responseSettings['cookies'], <String>[redactedSettingSentinel]);

    final stored = db.extensions.getExtension('nested-secret-ext')!;
    final storedAuth = stored.settings['auth'] as Map<String, Object?>;
    expect(storedAuth['token'], 'nested-existing-token-123');
    expect(storedAuth['apiKey'], 'nested-new-api-key-789');
    expect(storedAuth['username'], 'reader-b');
    expect(stored.settings['cookies'], <String>['nested-cookie-456']);
    expect(
      redactor.redactString('k=nested-new-api-key-789'),
      isNot(contains('nested-new-api-key-789')),
    );
  });

  test('preserves lastSyncedAt on repo upsert, rejects >105-char IDs, enforces CAS conflicts, and unstages if revoked mid-stage', () async {
    final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
    addTearDown(db.close);
    final extDir = Directory('${tempDir.path}/cas_ext');
    await extDir.create(recursive: true);

    final bundleV1 = Uint8List.fromList(utf8.encode('cas-bundle-v1'));
    final shaV1 = sha256.convert(bundleV1).toString();
    final shaV2 = sha256.convert(utf8.encode('cas-bundle-v2')).toString();

    final downloadStarted = Completer<void>();
    final downloadGate = Completer<void>();
    final stageStarted = Completer<void>();
    final stageGate = Completer<void>();
    final deletedStagedIds = <String>[];
    var catalogVersion = '1.0.0';
    var catalogSha = shaV1;
    var catalogUrl = 'https://repo.example.com/cas-v1.aix';

    final runnerClient = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8093',
      token: 'runner-secret',
      httpClient: MockClient((http.Request request) async {
        if (request.url.path == '/rpc/v1/catalogs/fetch') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'cas-ext',
                  'ecosystem': 'aidoku',
                  'name': 'CAS Ext',
                  'version': catalogVersion,
                  'downloadUrl': catalogUrl,
                  'sha256': catalogSha,
                },
              ],
            }),
            200,
          );
        }
        if (request.url.path == '/rpc/v1/artifacts/stage') {
          stageStarted.complete();
          await stageGate.future;
          return http.Response(
            jsonEncode(<String, Object?>{
              'stagedId': 'staged-mid-revoke',
              'sha256': shaV1,
              'sizeBytes': bundleV1.length,
            }),
            200,
          );
        }
        if (request.method == 'DELETE' &&
            request.url.path.startsWith('/rpc/v1/artifacts/')) {
          deletedStagedIds.add(request.url.path);
          return http.Response('', 204);
        }
        return http.Response('unexpected', 404);
      }),
    );
    addTearDown(runnerClient.close);

    final service = ExtensionService(
      database: db,
      extensionsDirectory: extDir,
      runnerClient: runnerClient,
      clock: () => fixedTestUtcNow,
      publicHttpClient: MockClient((_) async {
        if (!downloadStarted.isCompleted) {
          downloadStarted.complete();
          await downloadGate.future;
        }
        return http.Response.bytes(bundleV1, 200);
      }),
    );
    addTearDown(service.close);

    final repo = service.addRepository(
      name: 'CAS Repo',
      ecosystem: ExtensionEcosystem.aidoku,
      indexUrl: 'https://repo.example.com/cas/index.json',
    );
    await service.syncRepository(repo.id);
    final syncedAt = db.extensions.getRepository(repo.id)!.lastSyncedAt;
    expect(syncedAt, isNotNull);

    // Re-upserting repository with null lastSyncedAt preserves existing timestamp.
    db.extensions.upsertRepository(
      ExtensionRepository(
        id: repo.id,
        name: 'CAS Repo Renamed',
        ecosystem: ExtensionEcosystem.aidoku,
        indexUrl: repo.indexUrl,
        enabled: true,
        lastSyncedAt: null,
        createdAt: repo.createdAt,
      ),
    );
    expect(db.extensions.getRepository(repo.id)!.lastSyncedAt, syncedAt);

    // ID > 105 chars, .., or leading punctuation are rejected so
    // deriveStagedArtifactId cannot truncate/collide or traverse.
    for (final invalidId in <String>[
      'a' * 106,
      'foo..bar',
      '.hidden',
      '-dash',
      '_under',
    ]) {
      expect(
        () => service.addRepository(
          name: 'Invalid ID Repo',
          ecosystem: ExtensionEcosystem.paperback,
          indexUrl: 'https://repo.example.com/invalid/index.json',
          id: invalidId,
        ),
        throwsA(isA<ValidationError>()),
        reason: 'Expected "$invalidId" to be rejected',
      );
    }

    // Sync changing manifest while installExtension download is in flight -> CAS 409.
    final installFuture = service.installExtension('cas-ext');
    await downloadStarted.future;
    catalogVersion = '2.0.0';
    catalogSha = shaV2;
    catalogUrl = 'https://repo.example.com/cas-v2.aix';
    await service.syncRepository(repo.id);
    downloadGate.complete();
    await expectLater(installFuture, throwsA(isA<ConflictError>()));

    // Direct CAS mismatch on approveExtension throws 409.
    db.extensions.setInstalledArtifact(
      id: 'cas-ext',
      artifactPath: '${extDir.path}/cas-ext.aix',
      sha256: shaV1,
    );
    await File('${extDir.path}/cas-ext.aix').writeAsBytes(bundleV1);
    expect(
      () => db.extensions.approveExtension(
        'cas-ext',
        shaV1,
        expectedArtifactPath: '${extDir.path}/stale.aix',
      ),
      throwsA(isA<ConflictError>()),
    );
    db.extensions.approveExtension(
      'cas-ext',
      shaV1,
      expectedArtifactPath: '${extDir.path}/cas-ext.aix',
    );

    // Revoking approval in DB while stageArtifact is in flight immediately unstages.
    final stageFuture = service.ensureApprovedAndStage('cas-ext');
    await stageStarted.future;
    db.extensions.setStatus('cas-ext', ExtensionStatus.disabled);
    stageGate.complete();
    await expectLater(stageFuture, throwsA(isA<ForbiddenError>()));
    expect(deletedStagedIds, contains('/rpc/v1/artifacts/staged-mid-revoke'));
  });

  test('deleteRepository removes DB rows before async runner unstage and file cleanup', () async {
    final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
    addTearDown(db.close);
    final extDir = Directory('${tempDir.path}/delete_order_ext');
    await extDir.create(recursive: true);

    final bundle = Uint8List.fromList(utf8.encode('delete-order-bundle'));
    final sha = sha256.convert(bundle).toString();
    late final ExtensionRepository repo;
    bool? repoRowDuringDelete;
    bool? extRowDuringDelete;

    final runnerClient = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8093',
      token: 'runner-secret',
      httpClient: MockClient((http.Request request) async {
        if (request.url.path == '/rpc/v1/catalogs/fetch') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'del-order-ext',
                  'ecosystem': 'aidoku',
                  'name': 'Delete Order Ext',
                  'version': '1.0.0',
                  'downloadUrl': 'https://repo.example.com/del.aix',
                  'sha256': sha,
                },
              ],
            }),
            200,
          );
        }
        if (request.url.path == '/rpc/v1/artifacts/stage') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'stagedId': 'staged-del-order',
              'sha256': sha,
              'sizeBytes': bundle.length,
            }),
            200,
          );
        }
        if (request.method == 'DELETE' &&
            request.url.path == '/rpc/v1/artifacts/staged-del-order') {
          repoRowDuringDelete = db.extensions.getRepository(repo.id) != null;
          extRowDuringDelete =
              db.extensions.getExtension('del-order-ext') != null;
          return http.Response('', 204);
        }
        return http.Response('unexpected', 404);
      }),
    );
    addTearDown(runnerClient.close);

    final service = ExtensionService(
      database: db,
      extensionsDirectory: extDir,
      runnerClient: runnerClient,
      publicHttpClient: MockClient(
        (_) async => http.Response.bytes(bundle, 200),
      ),
      clock: () => fixedTestUtcNow,
    );
    addTearDown(service.close);

    repo = service.addRepository(
      name: 'Delete Order Repo',
      ecosystem: ExtensionEcosystem.aidoku,
      indexUrl: 'https://repo.example.com/del/index.json',
    );
    await service.syncRepository(repo.id);
    final installed = await service.installExtension('del-order-ext');
    await service.approveExtension('del-order-ext', expectedSha256: sha);
    await service.ensureApprovedAndStage('del-order-ext');

    await service.deleteRepository(repo.id);
    expect(repoRowDuringDelete, isFalse);
    expect(extRowDuringDelete, isFalse);
    expect(await File(installed.artifactPath!).exists(), isFalse);
  });

  test('syncRepositoryBatch prunes removed pending_approval rows while preserving digest_changed and installed rows', () async {
    final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
    addTearDown(db.close);
    final repo = ExtensionRepository(
      id: 'prune-repo',
      name: 'Prune Repo',
      ecosystem: ExtensionEcosystem.aidoku,
      indexUrl: 'https://repo.example.com/prune/index.json',
      enabled: true,
      createdAt: fixedTestUtcNow.toIso8601String(),
    );
    db.extensions.upsertRepository(repo);
    final shaV1 = 'a' * 64;
    final shaV2 = 'b' * 64;
    final shaRemoved = 'c' * 64;
    final shaInstalled = 'd' * 64;

    DiscoveredExtensionInput entry(
      String id,
      String sha, {
      String version = '1.0.0',
    }) => DiscoveredExtensionInput(
      id: id,
      ecosystem: ExtensionEcosystem.aidoku,
      name: id,
      version: version,
      downloadUrl: 'https://repo.example.com/$id-$version.aix',
      sha256: sha,
      languages: const <String>['en'],
      contentRating: 'safe',
    );

    db.extensions.syncRepositoryBatch(
      repoId: repo.id,
      entries: <DiscoveredExtensionInput>[
        entry('removed-pending', shaRemoved),
        entry('digest-changed-ext', shaV1),
        entry('installed-ext', shaInstalled),
      ],
    );
    db.extensions.setInstalledArtifact(
      id: 'digest-changed-ext',
      artifactPath: '${tempDir.path}/d.aix',
    );
    db.extensions.approveExtension('digest-changed-ext', shaV1);
    // Trigger digest_changed (sets artifact_path = NULL while keeping approved_sha256).
    db.extensions.syncRepositoryBatch(
      repoId: repo.id,
      entries: <DiscoveredExtensionInput>[
        entry('removed-pending', shaRemoved),
        entry('digest-changed-ext', shaV2, version: '2.0.0'),
        entry('installed-ext', shaInstalled),
      ],
    );
    db.extensions.setInstalledArtifact(
      id: 'installed-ext',
      artifactPath: '${tempDir.path}/i.aix',
    );

    // Re-sync omitting all three entries: only uninstalled pending_approval is pruned.
    db.extensions.syncRepositoryBatch(
      repoId: repo.id,
      entries: const <DiscoveredExtensionInput>[],
    );
    expect(db.extensions.getExtension('removed-pending'), isNull);
    expect(
      db.extensions.getExtension('digest-changed-ext')?.status,
      ExtensionStatus.digestChanged,
    );
    expect(db.extensions.getExtension('installed-ext'), isNotNull);
  });

  test('setInstalledArtifact and approveExtension reject concurrent ecosystem or apiFamily changes', () {
    final db = InkarrDatabase.inMemory();
    addTearDown(db.close);
    final repo = ExtensionRepository(
      id: 'cas-repo',
      name: 'CAS Repo',
      ecosystem: ExtensionEcosystem.aidoku,
      indexUrl: 'https://repo.example.com/cas/index.json',
      enabled: true,
      createdAt: '2026-12-01T00:00:00Z',
    );
    db.extensions.upsertRepository(repo);
    final sha = 'e' * 64;
    final artifactPath = '${tempDir.path}/cas.aix';

    DiscoveredExtensionInput entry({
      ExtensionEcosystem ecosystem = ExtensionEcosystem.aidoku,
      String? apiFamily,
    }) => DiscoveredExtensionInput(
      id: 'cas-ext',
      ecosystem: ecosystem,
      name: 'CAS Ext',
      version: '1.0.0',
      downloadUrl: 'https://repo.example.com/cas.aix',
      sha256: sha,
      languages: const <String>['en'],
      contentRating: 'safe',
      apiFamily: apiFamily,
    );

    db.extensions.syncRepositoryBatch(
      repoId: repo.id,
      entries: <DiscoveredExtensionInput>[entry()],
    );
    final snapshotNullFamily = db.extensions.getExtension('cas-ext')!;

    // Concurrent sync changes api_family from NULL -> 'v2' while keeping sha/url/version identical.
    db.extensions.syncRepositoryBatch(
      repoId: repo.id,
      entries: <DiscoveredExtensionInput>[entry(apiFamily: 'v2')],
    );
    expect(
      () => db.extensions.setInstalledArtifact(
        id: 'cas-ext',
        artifactPath: artifactPath,
        sha256: sha,
        expectedDownloadUrl: snapshotNullFamily.downloadUrl,
        expectedVersion: snapshotNullFamily.version,
        expectedSha256: snapshotNullFamily.sha256,
        expectedPolicy: snapshotNullFamily,
      ),
      throwsA(isA<ConflictError>()),
    );
    expect(db.extensions.getExtension('cas-ext')?.artifactPath, isNull);

    // Concurrent ecosystem change also triggers ConflictError on approveExtension.
    final snapshotV2 = db.extensions.getExtension('cas-ext')!;
    db.extensions.setInstalledArtifact(
      id: 'cas-ext',
      artifactPath: artifactPath,
      sha256: sha,
      expectedPolicy: snapshotV2,
    );
    db.extensions.syncRepositoryBatch(
      repoId: repo.id,
      entries: <DiscoveredExtensionInput>[
        entry(ecosystem: ExtensionEcosystem.tachi, apiFamily: 'v2'),
      ],
    );
    expect(
      () => db.extensions.approveExtension(
        'cas-ext',
        sha,
        expectedArtifactPath: artifactPath,
        expectedPolicy: snapshotV2,
      ),
      throwsA(isA<ConflictError>()),
    );
  });

  test('syncRepository parses, trims, deduplicates, persists, and serializes optional allowedHosts and hosts', () async {
    final db = InkarrDatabase.inMemory();
    addTearDown(db.close);
    final sha = 'f' * 64;

    final runnerClient = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8093',
      token: 'tok',
      httpClient: MockClient((request) async {
        return http.Response(
          jsonEncode(<String, Object?>{
            'extensions': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'ext-allowed',
                'ecosystem': 'aidoku',
                'name': 'Ext Allowed',
                'version': '1.0.0',
                'downloadUrl': 'https://repo.example.com/a.aix',
                'sha256': sha,
                'allowedHosts': const <String>[
                  ' DLSite.com ',
                  'dlsite.com',
                  '',
                  '*.example.com',
                ],
              },
              <String, Object?>{
                'id': 'ext-hosts',
                'ecosystem': 'aidoku',
                'name': 'Ext Hosts',
                'version': '1.0.0',
                'downloadUrl': 'https://repo.example.com/b.aix',
                'sha256': sha,
                'hosts': const <String>[' Example.org ', 'example.org'],
              },
            ],
          }),
          200,
        );
      }),
    );
    addTearDown(runnerClient.close);

    final service = ExtensionService(
      database: db,
      extensionsDirectory: Directory('${tempDir.path}/hosts_ext'),
      runnerClient: runnerClient,
    );
    addTearDown(service.close);

    final repo = service.addRepository(
      name: 'Hosts Repo',
      ecosystem: ExtensionEcosystem.aidoku,
      indexUrl: 'https://repo.example.com/index.json',
    );
    await service.syncRepository(repo.id);

    final allowedExt = db.extensions.getExtension('ext-allowed')!;
    expect(allowedExt.allowedHosts, const <String>[
      '*.example.com',
      'dlsite.com',
    ]);
    expect(allowedExt.toJson()['allowedHosts'], const <String>[
      '*.example.com',
      'dlsite.com',
    ]);

    final hostsExt = db.extensions.getExtension('ext-hosts')!;
    expect(hostsExt.allowedHosts, const <String>['example.org']);
    expect(hostsExt.toJson()['allowedHosts'], const <String>['example.org']);
  });

  test('mutating or omitting allowedHosts on an approved extension transitions to digest_changed and clears artifact', () async {
    final db = InkarrDatabase.inMemory();
    addTearDown(db.close);
    final extDir = Directory('${tempDir.path}/allowed_hosts_mut');
    await extDir.create(recursive: true);
    final bundle = Uint8List.fromList(utf8.encode('host-mut-bundle'));
    final sha = sha256.convert(bundle).toString();

    List<String>? currentAllowedHosts = <String>['example.com'];
    final runnerClient = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8093',
      token: 'tok',
      httpClient: MockClient((request) async {
        if (request.url.path == '/rpc/v1/catalogs/fetch') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'host-mut-ext',
                  'ecosystem': 'aidoku',
                  'name': 'Host Mut Ext',
                  'version': '1.0.0',
                  'downloadUrl': 'https://repo.example.com/host-mut.aix',
                  'sha256': sha,
                  'allowedHosts': ?currentAllowedHosts,
                },
              ],
            }),
            200,
          );
        }
        return http.Response('unexpected', 404);
      }),
    );
    addTearDown(runnerClient.close);

    final service = ExtensionService(
      database: db,
      extensionsDirectory: extDir,
      runnerClient: runnerClient,
      publicHttpClient: MockClient(
        (_) async => http.Response.bytes(bundle, 200),
      ),
    );
    addTearDown(service.close);

    final repo = service.addRepository(
      name: 'Host Mut Repo',
      ecosystem: ExtensionEcosystem.aidoku,
      indexUrl: 'https://repo.example.com/index.json',
    );
    await service.syncRepository(repo.id);
    final installedA = await service.installExtension('host-mut-ext');
    await service.approveExtension('host-mut-ext', expectedSha256: sha);
    expect(await File(installedA.artifactPath!).exists(), isTrue);

    // (a) Swapping allowedHosts with unchanged sha256/version/downloadUrl triggers digest_changed.
    currentAllowedHosts = <String>['dlsite.com'];
    final swapped = (await service.syncRepository(repo.id)).single;
    expect(swapped.status, ExtensionStatus.digestChanged);
    expect(swapped.artifactPath, isNull);
    expect(swapped.allowedHosts, const <String>['dlsite.com']);
    expect(await File(installedA.artifactPath!).exists(), isFalse);

    // Re-install and re-approve with ['dlsite.com'].
    final installedB = await service.installExtension('host-mut-ext');
    await service.approveExtension('host-mut-ext', expectedSha256: sha);
    expect(await File(installedB.artifactPath!).exists(), isTrue);

    // (b) Omitting allowedHosts on re-sync also triggers digest_changed and clears artifact.
    currentAllowedHosts = null;
    final omitted = (await service.syncRepository(repo.id)).single;
    expect(omitted.status, ExtensionStatus.digestChanged);
    expect(omitted.artifactPath, isNull);
    expect(omitted.allowedHosts, isEmpty);
    expect(await File(installedB.artifactPath!).exists(), isFalse);
  });

  test('syncRepository rejects invalid allowedHosts entries and non-list/non-string payloads', () async {
    final db = InkarrDatabase.inMemory();
    addTearDown(db.close);
    final sha = 'f' * 64;

    final cases = <Object?>[
      const <String>['com'],
      const <String>['*.com'],
      const <String>['localhost'],
      const <String>['10.0.0.1'],
      const <String>['.example.com'],
      const <Object?>['dlsite.com', 123],
      'dlsite.com',
    ];
    Object? activeAllowedHosts;

    final runnerClient = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8093',
      token: 'tok',
      httpClient: MockClient((request) async {
        return http.Response(
          jsonEncode(<String, Object?>{
            'extensions': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'invalid-host-ext',
                'ecosystem': 'aidoku',
                'name': 'Invalid Host Ext',
                'version': '1.0.0',
                'downloadUrl': 'https://repo.example.com/a.aix',
                'sha256': sha,
                'allowedHosts': activeAllowedHosts,
              },
            ],
          }),
          200,
        );
      }),
    );
    addTearDown(runnerClient.close);

    final service = ExtensionService(
      database: db,
      extensionsDirectory: Directory('${tempDir.path}/invalid_hosts_ext'),
      runnerClient: runnerClient,
    );
    addTearDown(service.close);

    final repo = service.addRepository(
      name: 'Invalid Hosts Repo',
      ecosystem: ExtensionEcosystem.aidoku,
      indexUrl: 'https://repo.example.com/index.json',
    );

    for (final rawHosts in cases) {
      activeAllowedHosts = rawHosts;
      await expectLater(
        service.syncRepository(repo.id),
        throwsA(isA<ValidationError>()),
        reason: 'Expected allowedHosts=$rawHosts to be rejected',
      );
    }
    expect(db.extensions.listExtensions(), isEmpty);
  });

  test('POST /api/v1/extensions/repos accepts optional name, derives URL fallback, auto-syncs, and preserves repo on sync error', () async {
    final db = InkarrDatabase.inMemory();
    final sha =
        'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
    var failCatalog = false;
    final app = InkarrApp.create(
      config: InkarrConfig(
        configDir: '${tempDir.path}/config_auto_sync',
        dataDir: '${tempDir.path}/data_auto_sync',
        mangaDir: '${tempDir.path}/data_auto_sync/media/manga',
        doujinshiDir: '${tempDir.path}/data_auto_sync/doujinshi',
        apiKey: 'test-api-key',
        runnerUrl: 'http://runner.internal:8093',
        runnerToken: 'runner-secret-token-12345',
      ),
      database: db,
      runnerHttpClient: MockClient((http.Request request) async {
        if (request.url.path == '/rpc/v1/catalogs/fetch') {
          if (failCatalog) {
            return http.Response(
              '{"error":"upstream failed with runner-secret-token-12345"}',
              502,
            );
          }
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'auto-sync-ext',
                  'ecosystem': 'aidoku',
                  'name': 'Auto Sync Ext',
                  'version': '1.0.0',
                  'downloadUrl': 'https://repo.example.com/auto.aix',
                  'sha256': sha,
                },
              ],
            }),
            200,
          );
        }
        return http.Response('unexpected', 404);
      }),
    );
    addTearDown(app.close);

    final sessionHeaders = issueTestSessionHeaders(db);

    // Non-string name must fail validation (400).
    final badName = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8092/api/v1/extensions/repos'),
        headers: <String, String>{
          ...sessionHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{
          'name': 123,
          'ecosystem': 'aidoku',
          'indexUrl': 'https://repo.example.com/bad/index.json',
        }),
      ),
    );
    expect(badName.statusCode, 400);

    // Omitted name derives clean fallback from path segment and auto-syncs.
    final created = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8092/api/v1/extensions/repos'),
        headers: <String, String>{
          ...sessionHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{
          'ecosystem': 'aidoku',
          'indexUrl': 'https://repo.example.com/manga-feed/index.json',
        }),
      ),
    );
    expect(created.statusCode, 201);
    final createdJson =
        jsonDecode(await created.readAsString()) as Map<String, Object?>;
    expect(createdJson['name'], 'manga-feed');
    expect(createdJson['synced'], 1);
    expect(createdJson['syncError'], isNull);
    expect(createdJson['lastSyncedAt'], isNotNull);
    expect(db.extensions.listExtensions().map((e) => e.id), <String>[
      'auto-sync-ext',
    ]);

    // Failed auto-sync keeps the saved repo row and returns 201 with redacted syncError.
    failCatalog = true;
    final failedSync = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8092/api/v1/extensions/repos'),
        headers: <String, String>{
          ...sessionHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{
          'name': '   ',
          'ecosystem': 'aidoku',
          'indexUrl': 'https://repo.example.com/index.json',
        }),
      ),
    );
    expect(failedSync.statusCode, 201);
    final failedBody = await failedSync.readAsString();
    expect(failedBody, isNot(contains('runner-secret-token-12345')));
    final failedJson = jsonDecode(failedBody) as Map<String, Object?>;
    expect(failedJson['name'], 'repo.example.com');
    expect(failedJson['synced'], 0);
    expect(failedJson['syncError'], isA<String>());
    expect((failedJson['syncError'] as String).trim(), isNotEmpty);
    expect(db.extensions.getRepository(failedJson['id'] as String), isNotNull);
  });

  test('Slice 2 parity: fallback unstage, tampered artifact deletion, updateSettings rotation/depth, allowed_hosts CAS, and cross-provider findByExternalId conflict', () async {
    final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
    addTearDown(db.close);
    final extDir = Directory('${tempDir.path}/slice2_ext_parity');
    await extDir.create(recursive: true);
    final bundle = Uint8List.fromList(utf8.encode('slice2-parity-bundle'));
    final sha = sha256.convert(bundle).toString();
    final deletedPaths = <String>[];
    final redactor = SecretRedactor();

    final runnerClient = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8093',
      token: 'runner-secret',
      redactor: redactor,
      httpClient: MockClient((http.Request request) async {
        if (request.url.path == '/rpc/v1/catalogs/fetch') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'parity-ext',
                  'ecosystem': 'aidoku',
                  'name': 'Parity Ext',
                  'version': '1.0.0',
                  'downloadUrl': 'https://repo.example.com/parity.aix',
                  'sha256': sha,
                  'allowedHosts': const <String>['example.com'],
                },
              ],
            }),
            200,
          );
        }
        if (request.url.path == '/rpc/v1/artifacts/stage') {
          final stagedId = deriveStagedArtifactId('aidoku', 'parity-ext', sha);
          return http.Response(
            jsonEncode(<String, Object?>{
              'stagedId': stagedId,
              'sha256': sha,
              'sizeBytes': bundle.length,
            }),
            200,
          );
        }
        if (request.method == 'DELETE' &&
            request.url.path.startsWith('/rpc/v1/artifacts/')) {
          deletedPaths.add(request.url.path);
          return http.Response('', 204);
        }
        return http.Response('unexpected', 404);
      }),
    );
    addTearDown(runnerClient.close);

    final service = ExtensionService(
      database: db,
      extensionsDirectory: extDir,
      runnerClient: runnerClient,
      secretRedactor: redactor,
      publicHttpClient: MockClient(
        (_) async => http.Response.bytes(bundle, 200),
      ),
      clock: () => fixedTestUtcNow,
    );
    addTearDown(service.close);

    final repo = service.addRepository(
      name: 'Parity Repo',
      ecosystem: ExtensionEcosystem.aidoku,
      indexUrl: 'https://repo.example.com/parity/index.json',
    );
    await service.syncRepository(repo.id);
    final installed = await service.installExtension('parity-ext');

    // 1. approveExtension deletes tampered on-disk artifact.
    await File(installed.artifactPath!).writeAsString('tampered-approve');
    await expectLater(
      service.approveExtension('parity-ext', expectedSha256: sha),
      throwsA(isA<ConflictError>()),
    );
    expect(await File(installed.artifactPath!).exists(), isFalse);

    // 2. ensureApprovedAndStage deletes tampered on-disk artifact and unstages.
    final reinstalled = await service.installExtension('parity-ext');
    await service.approveExtension('parity-ext', expectedSha256: sha);
    await File(reinstalled.artifactPath!).writeAsString('tampered-stage');
    await expectLater(
      service.ensureApprovedAndStage('parity-ext'),
      throwsA(isA<ForbiddenError>()),
    );
    expect(await File(reinstalled.artifactPath!).exists(), isFalse);
    final expectedStagedId = deriveStagedArtifactId(
      'aidoku',
      'parity-ext',
      sha,
    );
    expect(deletedPaths, contains('/rpc/v1/artifacts/$expectedStagedId'));

    // 3. updateSettings enforces nesting depth, unregisters superseded secrets,
    // and unstages on secret change.
    await service.installExtension('parity-ext');
    await service.approveExtension('parity-ext', expectedSha256: sha);
    deletedPaths.clear();
    Map<String, Object?> deep = <String, Object?>{'leaf': 'v'};
    for (var i = 0; i < 18; i++) {
      deep = <String, Object?>{'nested': deep};
    }
    await expectLater(
      Future<void>.sync(() => service.updateSettings('parity-ext', deep)),
      throwsA(isA<ValidationError>()),
    );

    await service.updateSettings('parity-ext', const <String, Object?>{
      'apiToken': 'old-secret-token-1234',
    });
    expect(redactor.redactString('old-secret-token-1234'), '[REDACTED]');
    deletedPaths.clear();
    await service.updateSettings('parity-ext', const <String, Object?>{
      'apiToken': 'new-secret-token-5678',
    });
    expect(
      redactor.redactString('old-secret-token-1234'),
      'old-secret-token-1234',
    );
    expect(redactor.redactString('new-secret-token-5678'), '[REDACTED]');
    expect(deletedPaths, contains('/rpc/v1/artifacts/$expectedStagedId'));

    // 4. Fresh ExtensionService (simulating restart) still unstages via deriveStagedArtifactId.
    deletedPaths.clear();
    final restartedService = ExtensionService(
      database: db,
      extensionsDirectory: extDir,
      runnerClient: runnerClient,
      secretRedactor: redactor,
      clock: () => fixedTestUtcNow,
    );
    addTearDown(restartedService.close);
    await restartedService.disableExtension('parity-ext');
    expect(deletedPaths, contains('/rpc/v1/artifacts/$expectedStagedId'));

    // 5. setInstalledArtifact CAS check includes allowed_hosts_json.
    final snapshot = db.extensions.getExtension('parity-ext')!;
    db.extensions.syncRepositoryBatch(
      repoId: repo.id,
      entries: <DiscoveredExtensionInput>[
        DiscoveredExtensionInput(
          id: 'parity-ext',
          ecosystem: ExtensionEcosystem.aidoku,
          name: 'Parity Ext',
          version: '1.0.0',
          downloadUrl: 'https://repo.example.com/parity.aix',
          sha256: sha,
          languages: const <String>['en'],
          contentRating: 'safe',
          allowedHosts: const <String>['other.example.com'],
        ),
      ],
    );
    expect(
      () => db.extensions.setInstalledArtifact(
        id: 'parity-ext',
        artifactPath: '${extDir.path}/new.aix',
        sha256: sha,
        expectedPolicy: snapshot,
      ),
      throwsA(isA<ConflictError>()),
    );

    // 6. MangaWorkRepository.findByExternalId throws ConflictError on cross-provider collision.
    final nowStr = formatSqliteUtcTimestamp(fixedTestUtcNow);
    for (final provider in const <String>['prov-a', 'prov-b']) {
      db.works.upsert(
        MangaWorkRecord(
          externalId: 'shared-manga-id',
          providerId: provider,
          canonicalIds: <String, String>{provider: 'shared-manga-id'},
          title: 'Work $provider',
          authors: const <String>[],
          artists: const <String>[],
          tags: const <String>[],
          isAdult: false,
          relativePath: 'manga/$provider',
          pageCount: 1,
          chapterCount: 1,
          updatedAt: nowStr,
        ),
      );
    }
    expect(
      () => db.works.findByExternalId('shared-manga-id'),
      throwsA(isA<ConflictError>()),
    );
  });
}
