import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:phonarr_core/phonarr_core.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

Uint8List _buildPxArchive({
  required String id,
  required List<String> allowedHosts,
  String jpProxyPolicy = 'never',
  String script = 'console.log("ok");',
  String? extraEntryName,
  int? extraEntryMode,
}) {
  final archive = Archive();
  final manifest = jsonEncode(<String, Object?>{
    'id': id,
    'name': 'Sample Audio',
    'version': '1.0.0',
    'baseUrl': 'https://audio.example.com',
    'allowedHosts': allowedHosts,
    'jpProxyPolicy': jpProxyPolicy,
    'contentRating': 'safe',
  });
  archive
    ..addFile(ArchiveFile.bytes('Payload/source.json', utf8.encode(manifest)))
    ..addFile(ArchiveFile.bytes('Payload/main.js', utf8.encode(script)));
  if (extraEntryName != null) {
    final extra = ArchiveFile.bytes(extraEntryName, utf8.encode('x'));
    if (extraEntryMode != null) {
      extra.mode = extraEntryMode;
    }
    archive.addFile(extra);
  }
  return Uint8List.fromList(ZipEncoder().encodeBytes(archive));
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('phonarr_trust_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('enforces pending_approval -> approved -> digest_changed TrustGate with artifact cleanup', () async {
    final db = PhonarrDatabase.inMemory();
    addTearDown(db.close);

    final bundleV1 = _buildPxArchive(
      id: 'sample-audio',
      allowedHosts: const <String>['audio.example.com'],
      script: 'console.log("v1");',
    );
    final shaV1 = sha256.convert(bundleV1).toString();
    final bundleV2 = _buildPxArchive(
      id: 'sample-audio',
      allowedHosts: const <String>['audio.example.com'],
      script: 'console.log("v2");',
    );
    final shaV2 = sha256.convert(bundleV2).toString();

    var activeVersion = 1;
    var serveCorrupted = false;

    final extensionHttp = MockClient((http.Request request) async {
      if (request.url.path == '/repo/index.json') {
        final sha = activeVersion == 1 ? shaV1 : shaV2;
        return http.Response(
          jsonEncode(<String, Object?>{
            'extensions': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'sample-audio',
                'name': 'Sample Audio',
                'version': '$activeVersion.0.0',
                // Relative downloadUrl must resolve against indexUrl (H6).
                'downloadUrl': './sample-v$activeVersion.px',
                'sha256': sha,
                'allowedHosts': const <String>['AUDIO.EXAMPLE.COM.'],
                'jpProxyPolicy': 'never',
                'contentRating': 'safe',
                'capabilities': const <String>['browse', 'search'],
              },
            ],
          }),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      }
      if (serveCorrupted) {
        return http.Response('tampered', 200);
      }
      return http.Response.bytes(activeVersion == 1 ? bundleV1 : bundleV2, 200);
    });

    final stagedCalls = <String>[];
    final deletedCalls = <String>[];
    final runnerHttp = MockClient((http.Request request) async {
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
      baseUrl: 'http://runner.internal:8091',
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
      name: 'Community Audio',
      indexUrl: 'https://repo.example.com/repo/index.json',
    );
    final syncedV1 = await service.syncRepository(repo.id);
    expect(syncedV1.single.status, ExtensionStatus.pendingApproval);
    expect(
      syncedV1.single.downloadUrl,
      'https://repo.example.com/repo/sample-v1.px',
    );
    expect(syncedV1.single.allowedHosts, const <String>['audio.example.com']);

    // Corrupted download must fail closed.
    serveCorrupted = true;
    await expectLater(
      service.installExtension('sample-audio'),
      throwsA(isA<ConflictError>()),
    );
    serveCorrupted = false;

    final installedV1 = await service.installExtension('sample-audio');
    expect(installedV1.status, ExtensionStatus.pendingApproval);
    expect(installedV1.artifactPath, isNotNull);
    final v1FilePath = installedV1.artifactPath!;
    expect(await File(v1FilePath).exists(), isTrue);

    // Execution must be blocked before approval.
    await expectLater(
      service.ensureApprovedAndStage('sample-audio'),
      throwsA(isA<ForbiddenError>()),
    );

    // Wrong expectedSha256 must fail with ConflictError (H2).
    await expectLater(
      service.approveExtension('sample-audio', expectedSha256: shaV2),
      throwsA(isA<ConflictError>()),
    );

    // Explicit approval with matching expectedSha256 allows staging.
    final approvedV1 = await service.approveExtension(
      'sample-audio',
      expectedSha256: shaV1,
    );
    expect(approvedV1.status, ExtensionStatus.approved);
    final stagedId = await service.ensureApprovedAndStage('sample-audio');
    expect(stagedId, 'staged-1');
    expect(stagedCalls, <String>[shaV1]);

    // Digest change transitions to digest_changed, unstages old runner artifact,
    // and deletes the old .px file on disk (M2).
    activeVersion = 2;
    final syncedV2 = await service.syncRepository(repo.id);
    expect(syncedV2.single.status, ExtensionStatus.digestChanged);
    expect(syncedV2.single.artifactPath, isNull);
    expect(deletedCalls, contains('/rpc/v1/artifacts/staged-1'));
    expect(await File(v1FilePath).exists(), isFalse);
    await expectLater(
      service.ensureApprovedAndStage('sample-audio'),
      throwsA(isA<ForbiddenError>()),
    );

    // Re-install and re-approve v2 resumes staging.
    final installedV2 = await service.installExtension('sample-audio');
    final v2FilePath = installedV2.artifactPath!;
    final approvedV2 = await service.approveExtension(
      'sample-audio',
      expectedSha256: shaV2,
    );
    expect(approvedV2.status, ExtensionStatus.approved);
    final stagedIdV2 = await service.ensureApprovedAndStage('sample-audio');
    expect(stagedIdV2, 'staged-2');
    expect(stagedCalls, <String>[shaV1, shaV2]);

    // Disabling unstages from runner and blocks further execution.
    final disabled = await service.disableExtension('sample-audio');
    expect(disabled.status, ExtensionStatus.disabled);
    expect(deletedCalls, contains('/rpc/v1/artifacts/staged-2'));
    await expectLater(
      service.ensureApprovedAndStage('sample-audio'),
      throwsA(isA<ForbiddenError>()),
    );

    // Deleting the repository removes the .px file on disk (M2).
    expect(await File(v2FilePath).exists(), isTrue);
    await service.deleteRepository(repo.id);
    expect(await File(v2FilePath).exists(), isFalse);
  });

  test('blocks cross-repo hijacking, policy escalation, and mismatched .px source.json (H1/H6)', () async {
    final db = PhonarrDatabase.inMemory();
    addTearDown(db.close);

    final goodBundle = _buildPxArchive(
      id: 'audio-ext',
      allowedHosts: const <String>['audio.example.com'],
    );
    final goodSha = sha256.convert(goodBundle).toString();

    final mismatchedHostsBundle = _buildPxArchive(
      id: 'audio-ext',
      allowedHosts: const <String>['evil.example.com'],
    );
    final mismatchedHostsSha = sha256.convert(mismatchedHostsBundle).toString();

    final mismatchedPolicyBundle = _buildPxArchive(
      id: 'audio-ext',
      allowedHosts: const <String>['audio.example.com'],
      jpProxyPolicy: 'always',
    );
    final mismatchedPolicySha = sha256
        .convert(mismatchedPolicyBundle)
        .toString();

    final traversalBundle = _buildPxArchive(
      id: 'audio-ext',
      allowedHosts: const <String>['audio.example.com'],
      extraEntryName: '../escape.js',
    );
    final traversalSha = sha256.convert(traversalBundle).toString();

    final symlinkBundle = _buildPxArchive(
      id: 'audio-ext',
      allowedHosts: const <String>['audio.example.com'],
      extraEntryName: 'Payload/link.js',
      extraEntryMode: 0xA1FF,
    );
    final symlinkSha = sha256.convert(symlinkBundle).toString();

    var repo1DownloadUrl = 'https://repo.example.com/good.px';
    var repo1Sha = goodSha;
    var repo1Hosts = const <String>['audio.example.com'];
    var repo1Policy = 'never';

    final httpClient = MockClient((http.Request request) async {
      switch (request.url.path) {
        case '/repo1.json':
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'audio-ext',
                  'name': 'Audio Ext',
                  'version': '1.0.0',
                  'downloadUrl': repo1DownloadUrl,
                  'sha256': repo1Sha,
                  'allowedHosts': repo1Hosts,
                  'jpProxyPolicy': repo1Policy,
                },
              ],
            }),
            200,
          );
        case '/repo2.json':
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'audio-ext',
                  'name': 'Hijack Attempt',
                  'version': '9.9.9',
                  'downloadUrl': 'https://evil.example.com/hijack.px',
                  'sha256': goodSha,
                  'allowedHosts': const <String>['audio.example.com'],
                  'jpProxyPolicy': 'never',
                },
              ],
            }),
            200,
          );
        case '/good.px':
          return http.Response.bytes(goodBundle, 200);
        case '/bad-hosts.px':
          return http.Response.bytes(mismatchedHostsBundle, 200);
        case '/bad-policy.px':
          return http.Response.bytes(mismatchedPolicyBundle, 200);
        case '/traversal.px':
          return http.Response.bytes(traversalBundle, 200);
        case '/symlink.px':
          return http.Response.bytes(symlinkBundle, 200);
        default:
          return http.Response('not found', 404);
      }
    });

    final runnerClient = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8091',
      token: 'runner-secret-token',
      httpClient: MockClient((_) async => http.Response('{}', 200)),
    );
    addTearDown(runnerClient.close);

    final service = ExtensionService(
      database: db,
      extensionsDirectory: Directory('${tempDir.path}/extensions'),
      runnerClient: runnerClient,
      publicHttpClient: httpClient,
    );
    addTearDown(service.close);

    final repo1 = service.addRepository(
      name: 'Primary',
      indexUrl: 'https://repo.example.com/repo1.json',
    );
    final repo2 = service.addRepository(
      name: 'Secondary',
      indexUrl: 'https://other.example.com/repo2.json',
    );

    await service.syncRepository(repo1.id);
    await service.installExtension('audio-ext');
    await service.approveExtension('audio-ext', expectedSha256: goodSha);

    // Cross-repo hijack must fail with ConflictError.
    await expectLater(
      service.syncRepository(repo2.id),
      throwsA(isA<ConflictError>()),
    );

    // Policy changes with same SHA-256 must transition to digest_changed and clear artifactPath.
    repo1Hosts = const <String>['audio.example.com', 'cdn.example.com'];
    var synced = await service.syncRepository(repo1.id);
    expect(synced.single.status, ExtensionStatus.digestChanged);
    expect(synced.single.artifactPath, isNull);

    repo1Hosts = const <String>['audio.example.com'];
    await service.syncRepository(repo1.id);
    await service.installExtension('audio-ext');
    await service.approveExtension('audio-ext', expectedSha256: goodSha);

    repo1Policy = 'always';
    synced = await service.syncRepository(repo1.id);
    expect(synced.single.status, ExtensionStatus.digestChanged);
    expect(synced.single.artifactPath, isNull);

    repo1Policy = 'never';
    await service.syncRepository(repo1.id);
    await service.installExtension('audio-ext');
    await service.approveExtension('audio-ext', expectedSha256: goodSha);

    repo1DownloadUrl = 'https://repo.example.com/good.px?mirror=1';
    synced = await service.syncRepository(repo1.id);
    expect(synced.single.status, ExtensionStatus.digestChanged);
    expect(synced.single.artifactPath, isNull);

    // Backslash downloadUrl must be rejected (H6).
    repo1DownloadUrl = r'https://repo.example.com\bad.px';
    await expectLater(
      service.syncRepository(repo1.id),
      throwsA(isA<ValidationError>()),
    );

    // Embedded source.json allowedHosts mismatch fails install.
    repo1DownloadUrl = 'https://repo.example.com/bad-hosts.px';
    repo1Sha = mismatchedHostsSha;
    await service.syncRepository(repo1.id);
    await expectLater(
      service.installExtension('audio-ext'),
      throwsA(isA<ConflictError>()),
    );

    // Embedded source.json jpProxyPolicy mismatch fails install.
    repo1DownloadUrl = 'https://repo.example.com/bad-policy.px';
    repo1Sha = mismatchedPolicySha;
    await service.syncRepository(repo1.id);
    await expectLater(
      service.installExtension('audio-ext'),
      throwsA(isA<ConflictError>()),
    );

    // Traversal and symlink entries inside .px fail closed.
    repo1DownloadUrl = 'https://repo.example.com/traversal.px';
    repo1Sha = traversalSha;
    await service.syncRepository(repo1.id);
    await expectLater(
      service.installExtension('audio-ext'),
      throwsA(isA<ForbiddenError>()),
    );

    repo1DownloadUrl = 'https://repo.example.com/symlink.px';
    repo1Sha = symlinkSha;
    await service.syncRepository(repo1.id);
    await expectLater(
      service.installExtension('audio-ext'),
      throwsA(isA<ForbiddenError>()),
    );
  });

  test('approve route requires matching expectedSha256 (H2)', () async {
    final db = PhonarrDatabase.inMemory();
    final bundle = _buildPxArchive(
      id: 'route-ext',
      allowedHosts: const <String>['audio.example.com'],
    );
    final sha = sha256.convert(bundle).toString();
    final extDir = Directory('${tempDir.path}/config/extensions');
    await extDir.create(recursive: true);
    final pxFile = File('${extDir.path}/route-ext.px');
    await pxFile.writeAsBytes(bundle);

    db.extensions.upsertDiscoveredExtension(
      id: 'route-ext',
      repoId: 'repo-1',
      name: 'Route Ext',
      version: '1.0.0',
      downloadUrl: 'https://repo.example.com/route-ext.px',
      sha256: sha,
      allowedHosts: const <String>['audio.example.com'],
      jpProxyPolicy: JpProxyPolicy.never,
      contentRating: 'safe',
      capabilities: const <String>['browse'],
    );
    db.extensions.setArtifactPath('route-ext', pxFile.path);

    final app = PhonarrApp.create(
      config: PhonarrConfig(
        configDir: '${tempDir.path}/config',
        dataDir: '${tempDir.path}/data',
        asmrDir: '${tempDir.path}/data/media/asmr',
        doujinshiDir: '${tempDir.path}/data/doujinshi',
        apiKey: 'test-api-key',
      ),
      database: db,
    );
    addTearDown(app.close);

    final missingDigest = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8090/api/v1/extensions/route-ext/approve'),
        headers: const <String, String>{
          'x-api-key': 'test-api-key',
          'content-type': 'application/json',
        },
        body: '{}',
      ),
    );
    expect(missingDigest.statusCode, 400);

    final wrongDigest = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8090/api/v1/extensions/route-ext/approve'),
        headers: const <String, String>{
          'x-api-key': 'test-api-key',
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{'expectedSha256': '0' * 64}),
      ),
    );
    expect(wrongDigest.statusCode, 409);

    final ok = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8090/api/v1/extensions/route-ext/approve'),
        headers: const <String, String>{
          'x-api-key': 'test-api-key',
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{'expectedSha256': sha}),
      ),
    );
    expect(ok.statusCode, 200);
  });

  test('rejects reserved/single-label hosts, non-public IPs, and Darwin FIFO/symlink entries (H2)', () async {
    const disallowedHosts = <String>[
      'localhost',
      'prowlarr',
      'router.local',
      'svc.internal',
      'gw.home.arpa',
      '127.0.0.1',
    ];
    for (final host in disallowedHosts) {
      expect(
        () => canonicalizeAllowedHosts(<String>[host]),
        throwsA(isA<ValidationError>()),
        reason: 'canonicalizeAllowedHosts should reject $host',
      );
      expect(
        validateStrictPublicHttpUrl('https://$host/index.json'),
        isNull,
        reason: 'validateStrictPublicHttpUrl should reject $host',
      );
    }
    expect(
      () => canonicalizeAllowedHosts(const <String>['*.local']),
      throwsA(isA<ValidationError>()),
    );
    expect(
      validateStrictPublicHttpUrl('https://repo.example.com/index.json'),
      isNotNull,
    );
    expect(
      validateStrictPublicHttpUrl('https://1.1.1.1/index.json'),
      isNotNull,
    );

    final db = PhonarrDatabase.inMemory();
    addTearDown(db.close);
    final darwinFifoBundle = _patchZipCentralDirectoryEntry(
      _buildPxArchive(
        id: 'darwin-ext',
        allowedHosts: const <String>['audio.example.com'],
        extraEntryName: 'Payload/pipe',
      ),
      entryName: 'Payload/pipe',
      versionMadeBy: (19 << 8) | 20,
      externalFileAttributes: 0x11B6 << 16,
    );
    final darwinFifoSha = sha256.convert(darwinFifoBundle).toString();

    final darwinSymlinkBundle = _patchZipCentralDirectoryEntry(
      _buildPxArchive(
        id: 'darwin-ext',
        allowedHosts: const <String>['audio.example.com'],
        extraEntryName: 'Payload/sym.js',
      ),
      entryName: 'Payload/sym.js',
      versionMadeBy: (19 << 8) | 20,
      externalFileAttributes: 0xA1FF << 16,
    );
    final darwinSymlinkSha = sha256.convert(darwinSymlinkBundle).toString();

    var badDownloadUrl = 'https://repo.example.com/good.px';
    var currentSha = darwinFifoSha;
    final service = ExtensionService(
      database: db,
      extensionsDirectory: Directory('${tempDir.path}/extensions'),
      runnerClient: RunnerRpcClient(
        baseUrl: 'http://runner.internal:8091',
        token: 'runner-secret',
        httpClient: MockClient((_) async => http.Response('{}', 200)),
      ),
      publicHttpClient: MockClient((http.Request request) async {
        if (request.url.path == '/index.json') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'darwin-ext',
                  'name': 'Darwin Ext',
                  'version': '1.0.0',
                  'downloadUrl': badDownloadUrl,
                  'sha256': currentSha,
                  'allowedHosts': const <String>['audio.example.com'],
                  'jpProxyPolicy': 'never',
                },
              ],
            }),
            200,
          );
        }
        if (request.url.path == '/fifo.px') {
          return http.Response.bytes(darwinFifoBundle, 200);
        }
        if (request.url.path == '/symlink.px') {
          return http.Response.bytes(darwinSymlinkBundle, 200);
        }
        return http.Response('not found', 404);
      }),
    );
    addTearDown(service.close);

    for (final host in disallowedHosts) {
      expect(
        () => service.addRepository(
          name: 'Bad Repo',
          indexUrl: 'https://$host/index.json',
        ),
        throwsA(isA<ValidationError>()),
        reason: 'addRepository should reject $host',
      );
    }

    final repo = service.addRepository(
      name: 'Valid Repo',
      indexUrl: 'https://repo.example.com/index.json',
    );
    for (final host in disallowedHosts) {
      badDownloadUrl = 'https://$host/ext.px';
      await expectLater(
        service.syncRepository(repo.id),
        throwsA(isA<ValidationError>()),
        reason: 'syncRepository downloadUrl should reject $host',
      );
    }

    badDownloadUrl = 'https://repo.example.com/fifo.px';
    currentSha = darwinFifoSha;
    await service.syncRepository(repo.id);
    await expectLater(
      service.installExtension('darwin-ext'),
      throwsA(isA<ForbiddenError>()),
    );

    badDownloadUrl = 'https://repo.example.com/symlink.px';
    currentSha = darwinSymlinkSha;
    await service.syncRepository(repo.id);
    await expectLater(
      service.installExtension('darwin-ext'),
      throwsA(isA<ForbiddenError>()),
    );
  });

  test(
    'withStagedExtension re-stages once after runner restart 404 (M1)',
    () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      final bundle = _buildPxArchive(
        id: 'restage-ext',
        allowedHosts: const <String>['audio.example.com'],
      );
      final sha = sha256.convert(bundle).toString();
      final extDir = Directory('${tempDir.path}/extensions');
      await extDir.create(recursive: true);
      final pxFile = File('${extDir.path}/restage-ext.px');
      await pxFile.writeAsBytes(bundle);

      db.extensions.upsertDiscoveredExtension(
        id: 'restage-ext',
        repoId: 'repo-1',
        name: 'Restage Ext',
        version: '1.0.0',
        downloadUrl: 'https://repo.example.com/restage-ext.px',
        sha256: sha,
        allowedHosts: const <String>['audio.example.com'],
        jpProxyPolicy: JpProxyPolicy.never,
        contentRating: 'safe',
        capabilities: const <String>['browse'],
      );
      db.extensions.setArtifactPath('restage-ext', pxFile.path);
      db.extensions.approveExtension('restage-ext', sha);

      var stageCount = 0;
      final usedStagedIds = <String>[];
      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8091',
        token: 'runner-secret',
        httpClient: MockClient((http.Request request) async {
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
              return http.Response('{"error":"artifact missing"}', 404);
            }
            return http.Response(
              jsonEncode(const <String, Object?>{
                'items': <Map<String, Object?>>[
                  <String, Object?>{
                    'providerId': 'restage-ext',
                    'externalId': 'work-1',
                    'title': 'Recovered Work',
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
        publicHttpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(service.close);

      final items = await service.withStagedExtension(
        'restage-ext',
        (stagedId) => runnerClient.browse(stagedId: stagedId),
      );
      expect(stageCount, 2);
      expect(usedStagedIds, <String>['staged-1', 'staged-2']);
      expect(items.single.title, 'Recovered Work');
    },
  );
}

Uint8List _patchZipCentralDirectoryEntry(
  Uint8List zipBytes, {
  required String entryName,
  required int versionMadeBy,
  required int externalFileAttributes,
}) {
  final patched = Uint8List.fromList(zipBytes);
  final data = ByteData.sublistView(patched);
  var offset = 0;
  while (offset + 46 <= patched.length) {
    if (data.getUint32(offset, Endian.little) == 0x02014B50) {
      final nameLength = data.getUint16(offset + 28, Endian.little);
      final extraLength = data.getUint16(offset + 30, Endian.little);
      final commentLength = data.getUint16(offset + 32, Endian.little);
      final nameStart = offset + 46;
      final nameEnd = nameStart + nameLength;
      if (nameEnd <= patched.length) {
        final name = utf8.decode(patched.sublist(nameStart, nameEnd));
        if (name == entryName) {
          data
            ..setUint16(offset + 4, versionMadeBy, Endian.little)
            ..setUint32(offset + 38, externalFileAttributes, Endian.little);
          return patched;
        }
      }
      offset = nameEnd + extraLength + commentLength;
      continue;
    }
    offset += 1;
  }
  throw StateError('Entry "$entryName" not found in ZIP central directory.');
}
