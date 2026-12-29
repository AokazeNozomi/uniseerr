import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:phonarr/phonarr.dart';
import 'package:phonarr/src/services/extension_repository_manifest.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';

Uint8List _buildPxArchive({
  required String id,
  required List<String> allowedHosts,
  String jpProxyPolicy = 'never',
  String contentRating = 'safe',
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
    'contentRating': contentRating,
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
    tempDir = await createPackageTestTempDir('phonarr_trust_test_');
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
                // Relative downloadUrl must resolve against indexUrl.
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

    // Wrong expectedSha256 must fail with ConflictError.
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
    // and deletes the old .px file on disk.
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

    // Deleting the repository removes the .px file on disk.
    expect(await File(v2FilePath).exists(), isTrue);
    await service.deleteRepository(repo.id);
    expect(await File(v2FilePath).exists(), isFalse);
  });

  test('blocks cross-repo hijacking, policy escalation, and mismatched .px source.json', () async {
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
                  'contentRating': 'safe',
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
                  'contentRating': 'safe',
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

    // Backslash downloadUrl must be rejected.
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

  test('approve route requires matching expectedSha256', () async {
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

    final sessionHeaders = issueTestSessionHeaders(db);
    final missingDigest = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8090/api/v1/extensions/route-ext/approve'),
        headers: <String, String>{
          ...sessionHeaders,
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
        headers: <String, String>{
          ...sessionHeaders,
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
        headers: <String, String>{
          ...sessionHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{'expectedSha256': sha}),
      ),
    );
    expect(ok.statusCode, 200);
  });

  test('rejects reserved/single-label hosts, non-public IPs, encrypted entries, and Darwin FIFO/symlink entries', () async {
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
                  'contentRating': 'safe',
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

    // Encrypted .px entry must be rejected by shared ZIP preflight.
    final encryptedBundle = _patchZipCentralDirectoryBitFlag(
      _buildPxArchive(
        id: 'darwin-ext',
        allowedHosts: const <String>['audio.example.com'],
      ),
      flagMask: 0x1,
    );
    final encryptedSha = sha256.convert(encryptedBundle).toString();
    final encryptedService = ExtensionService(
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
                  'name': 'Encrypted Ext',
                  'version': '1.0.0',
                  'downloadUrl': 'https://repo.example.com/enc.px',
                  'sha256': encryptedSha,
                  'allowedHosts': const <String>['audio.example.com'],
                  'jpProxyPolicy': 'never',
                  'contentRating': 'safe',
                },
              ],
            }),
            200,
          );
        }
        return http.Response.bytes(encryptedBundle, 200);
      }),
    );
    addTearDown(encryptedService.close);
    await encryptedService.syncRepository(repo.id);
    await expectLater(
      encryptedService.installExtension('darwin-ext'),
      throwsA(isA<ForbiddenError>()),
    );
  });

  test('clears artifactPath on disk-digest mismatch, rejects duplicate repo indexUrl with 409, and maps transport failures to UpstreamError', () async {
    final db = PhonarrDatabase.inMemory();
    addTearDown(db.close);
    final bundle = _buildPxArchive(
      id: 'tamper-ext',
      allowedHosts: const <String>['audio.example.com'],
    );
    final sha = sha256.convert(bundle).toString();
    final extDir = Directory('${tempDir.path}/tamper_extensions');
    await extDir.create(recursive: true);

    final service = ExtensionService(
      database: db,
      extensionsDirectory: extDir,
      runnerClient: RunnerRpcClient(
        baseUrl: 'http://runner.internal:8091',
        token: 'runner-secret',
        httpClient: MockClient((_) async => http.Response('{}', 200)),
      ),
      publicHttpClient: MockClient((http.Request request) async {
        if (request.url.path == '/transport-fail.json') {
          throw const SocketException('connection refused');
        }
        if (request.url.path == '/index.json') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'tamper-ext',
                  'name': 'Tamper Ext',
                  'version': '1.0.0',
                  'downloadUrl': 'https://repo.example.com/tamper.px',
                  'sha256': sha,
                  'allowedHosts': const <String>['audio.example.com'],
                  'jpProxyPolicy': 'never',
                  'contentRating': 'safe',
                },
              ],
            }),
            200,
          );
        }
        return http.Response.bytes(bundle, 200);
      }),
    );
    addTearDown(service.close);

    final repo = service.addRepository(
      id: 'repo-primary',
      name: 'Primary',
      indexUrl: 'https://repo.example.com/index.json',
    );
    expect(
      () => service.addRepository(
        id: 'repo-duplicate',
        name: 'Duplicate',
        indexUrl: 'https://repo.example.com/index.json',
      ),
      throwsA(isA<ConflictError>()),
    );

    final failRepo = service.addRepository(
      name: 'Offline Repo',
      indexUrl: 'https://repo.example.com/transport-fail.json',
    );
    await expectLater(
      service.syncRepository(failRepo.id),
      throwsA(isA<UpstreamError>()),
    );

    await service.syncRepository(repo.id);
    final installed = await service.installExtension('tamper-ext');
    final artifactFile = File(installed.artifactPath!);
    await artifactFile.writeAsString('tampered-before-approve');
    await expectLater(
      service.approveExtension('tamper-ext', expectedSha256: sha),
      throwsA(isA<ConflictError>()),
    );
    final afterApproveFail = db.extensions.getExtension('tamper-ext')!;
    expect(afterApproveFail.status, ExtensionStatus.digestChanged);
    expect(afterApproveFail.artifactPath, isNull);
    expect(await artifactFile.exists(), isFalse);

    // Re-install, approve, then tamper on disk before ensureApprovedAndStage.
    final reinstalled = await service.installExtension('tamper-ext');
    await service.approveExtension('tamper-ext', expectedSha256: sha);
    final reinstalledFile = File(reinstalled.artifactPath!);
    await reinstalledFile.writeAsString('tampered-after-approve');
    await expectLater(
      service.ensureApprovedAndStage('tamper-ext'),
      throwsA(isA<ForbiddenError>()),
    );
    final afterStageFail = db.extensions.getExtension('tamper-ext')!;
    expect(afterStageFail.status, ExtensionStatus.digestChanged);
    expect(afterStageFail.artifactPath, isNull);
    expect(await reinstalledFile.exists(), isFalse);
  });

  test('RunnerRpcClient preserves error code, 409, 415, and redacts runner token and ephemeral setting secrets', () async {
    final client = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8091',
      token: 'super-secret-runner-token',
      httpClient: MockClient((http.Request request) async {
        if (request.url.path == '/rpc/v1/sessions/browse') {
          return http.Response(
            jsonEncode(const <String, Object?>{
              'error': <String, Object?>{
                'code': 'digest_conflict',
                'message': 'bad super-secret-runner-token and ext-api-secret-xyz and sid=secret123 and eyJ-access-token',
              },
            }),
            409,
          );
        }
        return http.Response(
          jsonEncode(const <String, Object?>{
            'error': <String, Object?>{
              'code': 'bad_media',
              'message': 'unsupported media',
            },
          }),
          415,
        );
      }),
    );
    addTearDown(client.close);

    await expectLater(
      client.browse(
        stagedId: 'st-1',
        settings: const <String, Object?>{
          'apiKey': 'ext-api-secret-xyz',
          'cookies': <String>['sid=secret123'],
          'authTokens': <String, Object?>{'access': 'eyJ-access-token'},
        },
      ),
      throwsA(
        isA<ConflictError>()
            .having((e) => e.code, 'code', 'digest_conflict')
            .having(
              (e) => e.message,
              'message',
              allOf(
                isNot(contains('super-secret-runner-token')),
                isNot(contains('ext-api-secret-xyz')),
                isNot(contains('sid=secret123')),
                isNot(contains('eyJ-access-token')),
                contains('[REDACTED]'),
              ),
            ),
      ),
    );

    await expectLater(
      client.search(stagedId: 'st-1', query: 'rain'),
      throwsA(
        isA<UnsupportedMediaTypeError>().having(
          (e) => e.code,
          'code',
          'bad_media',
        ),
      ),
    );
  });

  test(
    'ExtensionService redacts, merges, and registers nested secret settings',
    () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      db.extensions.upsertDiscoveredExtension(
        id: 'nested-ext',
        repoId: 'repo-1',
        name: 'Nested Ext',
        version: '1.0.0',
        downloadUrl: 'https://repo.example.com/nested-ext.px',
        sha256: 'a' * 64,
        allowedHosts: const <String>['audio.example.com'],
        jpProxyPolicy: JpProxyPolicy.never,
        contentRating: 'safe',
        capabilities: const <String>['browse'],
      );
      db.extensions.updateSettings('nested-ext', const <String, Object?>{
        'cookies': <String>['sid=secret123'],
        'authTokens': <String, Object?>{
          'access': 'eyJ-old-access',
          'refresh': 'eyJ-old-refresh',
        },
        'region': 'jp',
      });

      final redactor = SecretRedactor();
      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8091',
        token: 'runner-secret',
        httpClient: MockClient((_) async => http.Response('{}', 200)),
        redactor: redactor,
      );
      addTearDown(runnerClient.close);

      final service = ExtensionService(
        database: db,
        extensionsDirectory: Directory('${tempDir.path}/nested_ext'),
        runnerClient: runnerClient,
        publicHttpClient: MockClient((_) async => http.Response('{}', 200)),
        secretRedactor: redactor,
      );
      addTearDown(service.close);

      // Pre-existing nested secrets are registered on load.
      expect(
        redactor.redactString('sid=secret123 eyJ-old-access eyJ-old-refresh'),
        '[REDACTED] [REDACTED] [REDACTED]',
      );

      // Partial update using [REDACTED] preserves existing nested secrets.
      final updated = await service.updateSettings(
        'nested-ext',
        const <String, Object?>{
          'cookies': <String>['[REDACTED]', 'sid=newcookie456'],
          'authTokens': <String, Object?>{
            'access': '[REDACTED]',
            'refresh': 'eyJ-new-refresh',
          },
          'region': 'en',
        },
      );

      expect(updated.settings, <String, Object?>{
        'cookies': <String>['sid=secret123', 'sid=newcookie456'],
        'authTokens': <String, Object?>{
          'access': 'eyJ-old-access',
          'refresh': 'eyJ-new-refresh',
        },
        'region': 'en',
      });

      // Serialized JSON recursively redacts nested secrets.
      expect(updated.toJson()['settings'], <String, Object?>{
        'cookies': <String>['[REDACTED]', '[REDACTED]'],
        'authTokens': <String, Object?>{
          'access': '[REDACTED]',
          'refresh': '[REDACTED]',
        },
        'region': 'en',
      });

      // Newly saved nested secrets are registered with the redactor.
      expect(
        redactor.redactString('sid=newcookie456 eyJ-new-refresh'),
        '[REDACTED] [REDACTED]',
      );
    },
  );

  test('withStagedExtension re-stages once after runner restart 404', () async {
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

    final page = await service.withStagedExtension(
      'restage-ext',
      (stagedId) => runnerClient.browse(stagedId: stagedId),
    );
    expect(stageCount, 2);
    expect(usedStagedIds, <String>['staged-1', 'staged-2']);
    expect(page.items.single.title, 'Recovered Work');
  });

  test('syncRepository rolls back atomically on later entry failure and verifies contentRating match', () async {
    final db = PhonarrDatabase.inMemory();
    addTearDown(db.close);
    final goodBundle = _buildPxArchive(
      id: 'ext-atomic-a',
      allowedHosts: const <String>['audio.example.com'],
    );
    final goodSha = sha256.convert(goodBundle).toString();
    final mismatchedRatingBundle = _buildPxArchive(
      id: 'ext-rating',
      allowedHosts: const <String>['audio.example.com'],
    );
    final ratingSha = sha256.convert(mismatchedRatingBundle).toString();

    var includeInvalidSecond = true;
    final deletedStaged = <String>[];
    final runnerClient = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8091',
      token: 'runner-secret',
      httpClient: MockClient((http.Request request) async {
        if (request.method == 'DELETE') {
          deletedStaged.add(request.url.path);
          return http.Response('', 204);
        }
        return http.Response(
          jsonEncode(<String, Object?>{
            'stagedId': deriveStagedArtifactId(
              'phonarr-px',
              'ext-cold',
              goodSha,
            ),
            'sha256': goodSha,
            'sizeBytes': goodBundle.length,
          }),
          200,
        );
      }),
    );
    addTearDown(runnerClient.close);

    final service = ExtensionService(
      database: db,
      extensionsDirectory: Directory('${tempDir.path}/atomic_ext'),
      runnerClient: runnerClient,
      publicHttpClient: MockClient((http.Request request) async {
        if (request.url.path == '/atomic.json') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'ext-atomic-a',
                  'name': 'Atomic A',
                  'version': '1.0.0',
                  'downloadUrl': 'https://repo.example.com/a.px',
                  'sha256': goodSha,
                  'allowedHosts': const <String>['audio.example.com'],
                  'jpProxyPolicy': 'never',
                  'contentRating': 'safe',
                },
                if (includeInvalidSecond)
                  <String, Object?>{
                    'id': 'ext-atomic-b',
                    'name': 'Atomic B',
                    'version': '1.0.0',
                    'downloadUrl': 'https://repo.example.com/b.px',
                    'sha256': 'not-a-valid-sha',
                    'allowedHosts': const <String>['audio.example.com'],
                    'jpProxyPolicy': 'never',
                    'contentRating': 'safe',
                  },
                <String, Object?>{
                  'id': 'ext-rating',
                  'name': 'Rating Mismatch',
                  'version': '1.0.0',
                  'downloadUrl': 'https://repo.example.com/rating.px',
                  'sha256': ratingSha,
                  'allowedHosts': const <String>['audio.example.com'],
                  'jpProxyPolicy': 'never',
                  'contentRating': 'adult',
                },
              ],
            }),
            200,
          );
        }
        if (request.url.path == '/rating.px') {
          return http.Response.bytes(mismatchedRatingBundle, 200);
        }
        return http.Response('not found', 404);
      }),
    );
    addTearDown(service.close);

    final repo = service.addRepository(
      name: 'Atomic Repo',
      indexUrl: 'https://repo.example.com/atomic.json',
    );
    await expectLater(
      service.syncRepository(repo.id),
      throwsA(isA<ValidationError>()),
    );
    // Entry 0 must NOT be committed and repo must NOT be marked synced.
    expect(db.extensions.getExtension('ext-atomic-a'), isNull);
    expect(db.extensions.getRepository(repo.id)!.lastSyncedAt, isNull);

    // Syncing valid entries succeeds; contentRating mismatch fails install.
    includeInvalidSecond = false;
    await service.syncRepository(repo.id);
    expect(db.extensions.getExtension('ext-atomic-a'), isNotNull);
    expect(db.extensions.getRepository(repo.id)!.lastSyncedAt, isNotNull);
    await expectLater(
      service.installExtension('ext-rating'),
      throwsA(isA<ConflictError>()),
    );

    // Cold-restart disableExtension unstages deterministically without prior cache.
    db.extensions.upsertDiscoveredExtension(
      id: 'ext-cold',
      repoId: repo.id,
      name: 'Cold Ext',
      version: '1.0.0',
      downloadUrl: 'https://repo.example.com/cold.px',
      sha256: goodSha,
      allowedHosts: const <String>['audio.example.com'],
      jpProxyPolicy: JpProxyPolicy.never,
      contentRating: 'safe',
      capabilities: const <String>['browse'],
    );
    db.extensions.approveExtension('ext-cold', goodSha);
    final coldService = ExtensionService(
      database: db,
      extensionsDirectory: Directory('${tempDir.path}/atomic_ext'),
      runnerClient: runnerClient,
      publicHttpClient: MockClient((_) async => http.Response('{}', 200)),
    );
    addTearDown(coldService.close);
    await coldService.disableExtension('ext-cold');
    final expectedStagedId = deriveStagedArtifactId(
      'phonarr-px',
      'ext-cold',
      goodSha,
    );
    expect(deletedStaged, contains('/rpc/v1/artifacts/$expectedStagedId'));
  });

  test('unregisters superseded secrets, keeps shared secrets, unstages on secret change, and rejects >16-depth settings with 400', () async {
    final db = PhonarrDatabase.inMemory();
    final redactor = SecretRedactor();
    final deletedStaged = <String>[];
    final extSha = 'a' * 64;
    final runnerClient = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8091',
      token: 'runner-secret',
      redactor: redactor,
      httpClient: MockClient((http.Request request) async {
        if (request.method == 'DELETE') {
          deletedStaged.add(request.url.path);
          return http.Response('', 204);
        }
        return http.Response('{}', 200);
      }),
    );

    db.extensions.upsertDiscoveredExtension(
      id: 'ext-one',
      repoId: 'repo-s',
      name: 'Ext One',
      version: '1.0.0',
      downloadUrl: 'https://repo.example.com/one.px',
      sha256: extSha,
      allowedHosts: const <String>['audio.example.com'],
      jpProxyPolicy: JpProxyPolicy.never,
      contentRating: 'safe',
      capabilities: const <String>['browse'],
    );
    db.extensions.upsertDiscoveredExtension(
      id: 'ext-two',
      repoId: 'repo-s',
      name: 'Ext Two',
      version: '1.0.0',
      downloadUrl: 'https://repo.example.com/two.px',
      sha256: extSha,
      allowedHosts: const <String>['audio.example.com'],
      jpProxyPolicy: JpProxyPolicy.never,
      contentRating: 'safe',
      capabilities: const <String>['browse'],
    );
    db.extensions.updateSettings('ext-one', const <String, Object?>{
      'apiToken': 'unique-old-secret-1234',
      'sharedToken': 'shared-secret-value-99',
    });
    db.extensions.updateSettings('ext-two', const <String, Object?>{
      'sharedToken': 'shared-secret-value-99',
    });

    final app = PhonarrApp.create(
      config: PhonarrConfig(
        configDir: '${tempDir.path}/depth_config',
        dataDir: '${tempDir.path}/depth_data',
        asmrDir: '${tempDir.path}/depth_data/media/asmr',
        doujinshiDir: '${tempDir.path}/depth_data/doujinshi',
        apiKey: 'test-api-key',
        runnerUrl: 'http://runner.internal:8091',
        runnerToken: 'runner-secret',
      ),
      database: db,
      redactor: redactor,
      runnerHttpClient: MockClient((http.Request request) async {
        if (request.method == 'DELETE') {
          deletedStaged.add(request.url.path);
          return http.Response('', 204);
        }
        return http.Response('{}', 200);
      }),
    );
    addTearDown(app.close);

    final service = ExtensionService(
      database: db,
      extensionsDirectory: Directory('${tempDir.path}/secret_ext'),
      runnerClient: runnerClient,
      publicHttpClient: MockClient((_) async => http.Response('{}', 200)),
      secretRedactor: redactor,
    );
    addTearDown(service.close);

    await service.updateSettings('ext-one', const <String, Object?>{
      'apiToken': 'replacement-secret-5678',
      'sharedToken': 'other-secret-value-42',
    });
    // Unique old secret is unregistered; shared secret held by ext-two stays redacted.
    expect(
      redactor.redactString('unique-old-secret-1234'),
      'unique-old-secret-1234',
    );
    expect(redactor.redactString('shared-secret-value-99'), '[REDACTED]');
    expect(redactor.redactString('replacement-secret-5678'), '[REDACTED]');
    final expectedOneStagedId = deriveStagedArtifactId(
      'phonarr-px',
      'ext-one',
      extSha,
    );
    expect(deletedStaged, contains('/rpc/v1/artifacts/$expectedOneStagedId'));

    // HTTP PUT /api/v1/extensions/{id}/settings rejects nesting depth > 16 with 400.
    Map<String, Object?> deep = <String, Object?>{'leaf': 'ok'};
    for (var depth = 0; depth < 18; depth++) {
      deep = <String, Object?>{'child': deep};
    }
    final sessionHeaders = issueTestSessionHeaders(db);
    final deepResponse = await app.handler(
      shelf.Request(
        'PUT',
        Uri.parse('http://localhost:8090/api/v1/extensions/ext-one/settings'),
        headers: <String, String>{
          ...sessionHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(deep),
      ),
    );
    expect(deepResponse.statusCode, 400);
  });

  test(
    'validates extension identifier format and rejects duplicate manifest ids',
    () {
      for (final invalidId in const <String>[
        '',
        '.leading-dot',
        '-leading-dash',
        '_leading-underscore',
        'a..b',
        '..hidden',
        'has space',
      ]) {
        expect(
          () => validateExtensionIdentifier(invalidId, 'extension id'),
          throwsA(isA<ValidationError>()),
          reason: 'should reject "$invalidId"',
        );
      }
      expect(
        () => validateExtensionIdentifier('valid.ext_1-a', 'extension id'),
        returnsNormally,
      );

      final sha = 'b' * 64;
      expect(
        () => parseRepositoryEntries(
          jsonEncode(<String, Object?>{
            'extensions': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'dup-ext',
                'name': 'First',
                'version': '1.0.0',
                'downloadUrl': './first.px',
                'sha256': sha,
                'allowedHosts': const <String>['audio.example.com'],
              },
              <String, Object?>{
                'id': 'dup-ext',
                'name': 'Second',
                'version': '2.0.0',
                'downloadUrl': './second.px',
                'sha256': sha,
                'allowedHosts': const <String>['audio.example.com'],
              },
            ],
          }),
          baseUri: Uri.parse('https://repo.example.com/index.json'),
          httpsOnly: true,
        ),
        throwsA(isA<ValidationError>()),
      );
    },
  );

  test(
    'transitions approved extension to digest_changed when contentRating flips',
    () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      final adultBundle = _buildPxArchive(
        id: 'rating-flip',
        allowedHosts: const <String>['audio.example.com'],
        contentRating: 'adult',
      );
      final sha = sha256.convert(adultBundle).toString();
      var manifestRating = 'adult';

      final service = ExtensionService(
        database: db,
        extensionsDirectory: Directory('${tempDir.path}/rating_flip_ext'),
        runnerClient: RunnerRpcClient(
          baseUrl: 'http://runner.internal:8091',
          token: 'runner-secret',
          httpClient: MockClient((_) async => http.Response('', 204)),
        ),
        publicHttpClient: MockClient((http.Request request) async {
          if (request.url.path == '/index.json') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'extensions': <Map<String, Object?>>[
                  <String, Object?>{
                    'id': 'rating-flip',
                    'name': 'Rating Flip',
                    'version': '1.0.0',
                    'downloadUrl': 'https://repo.example.com/rating-flip.px',
                    'sha256': sha,
                    'allowedHosts': const <String>['audio.example.com'],
                    'jpProxyPolicy': 'never',
                    'contentRating': manifestRating,
                  },
                ],
              }),
              200,
            );
          }
          return http.Response.bytes(adultBundle, 200);
        }),
      );
      addTearDown(service.close);

      final repo = service.addRepository(
        name: 'Rating Repo',
        indexUrl: 'https://repo.example.com/index.json',
      );
      await service.syncRepository(repo.id);
      await service.installExtension('rating-flip');
      await service.approveExtension('rating-flip', expectedSha256: sha);

      // Flipping contentRating (adult -> safe) with identical SHA-256 invalidates trust.
      manifestRating = 'safe';
      final resynced = await service.syncRepository(repo.id);
      expect(resynced.single.status, ExtensionStatus.digestChanged);
      expect(resynced.single.artifactPath, isNull);
      await expectLater(
        service.ensureApprovedAndStage('rating-flip'),
        throwsA(isA<ForbiddenError>()),
      );
    },
  );

  test('deleteRepository deletes DB rows before cleanup and installExtension rejects racing sync or delete without orphan files', () async {
    final db = PhonarrDatabase.inMemory();
    addTearDown(db.close);
    final bundleV1 = _buildPxArchive(
      id: 'race-ext',
      allowedHosts: const <String>['audio.example.com'],
      script: 'console.log("v1");',
    );
    final shaV1 = sha256.convert(bundleV1).toString();
    final bundleV2 = _buildPxArchive(
      id: 'race-ext',
      allowedHosts: const <String>['audio.example.com'],
      script: 'console.log("v2");',
    );
    final shaV2 = sha256.convert(bundleV2).toString();

    final extDir = Directory('${tempDir.path}/race_ext');
    await extDir.create(recursive: true);

    var currentSha = shaV1;
    var currentVersion = '1.0.0';
    Completer<void>? downloadGate;
    Completer<void>? downloadStarted;
    void Function()? onRunnerDelete;

    final service = ExtensionService(
      database: db,
      extensionsDirectory: extDir,
      runnerClient: RunnerRpcClient(
        baseUrl: 'http://runner.internal:8091',
        token: 'runner-secret',
        httpClient: MockClient((http.Request request) async {
          if (request.method == 'DELETE') {
            onRunnerDelete?.call();
            return http.Response('', 204);
          }
          return http.Response('{}', 200);
        }),
      ),
      publicHttpClient: MockClient((http.Request request) async {
        if (request.url.path == '/index.json') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'race-ext',
                  'name': 'Race Ext',
                  'version': currentVersion,
                  'downloadUrl': 'https://repo.example.com/race.px',
                  'sha256': currentSha,
                  'allowedHosts': const <String>['audio.example.com'],
                  'jpProxyPolicy': 'never',
                  'contentRating': 'safe',
                },
              ],
            }),
            200,
          );
        }
        downloadStarted?.complete();
        if (downloadGate != null) {
          await downloadGate.future;
        }
        return http.Response.bytes(bundleV1, 200);
      }),
    );
    addTearDown(service.close);

    final repo = service.addRepository(
      name: 'Race Repo',
      indexUrl: 'https://repo.example.com/index.json',
    );
    await service.syncRepository(repo.id);

    // 1) installExtension racing syncRepository (V1 -> V2) fails with 409 and leaves no orphan file.
    downloadGate = Completer<void>();
    downloadStarted = Completer<void>();
    final installFuture = service.installExtension('race-ext');
    await downloadStarted.future;
    currentSha = shaV2;
    currentVersion = '2.0.0';
    await service.syncRepository(repo.id);
    downloadGate.complete();
    await expectLater(installFuture, throwsA(isA<ConflictError>()));
    expect(extDir.listSync(), isEmpty);

    // 2) syncRepository does not delete an artifact file matching the current DB row's artifactPath.
    currentSha = shaV1;
    currentVersion = '1.0.0';
    downloadGate = null;
    downloadStarted = null;
    await service.syncRepository(repo.id);
    final installed = await service.installExtension('race-ext');
    final installedPath = installed.artifactPath!;
    expect(await File(installedPath).exists(), isTrue);
    onRunnerDelete = () {
      // Simulate a concurrent restore/reinstall pointing DB back to installedPath.
      db.extensions.setArtifactPath('race-ext', installedPath);
    };
    currentSha = shaV2;
    currentVersion = '2.0.0';
    await service.syncRepository(repo.id);
    expect(await File(installedPath).exists(), isTrue);

    // 3) deleteRepository deletes DB rows before runner cleanup runs.
    var sawRowsDeletedDuringCleanup = false;
    onRunnerDelete = () {
      sawRowsDeletedDuringCleanup =
          db.extensions.getRepository(repo.id) == null &&
          db.extensions.getExtension('race-ext') == null;
    };
    await service.deleteRepository(repo.id);
    expect(sawRowsDeletedDuringCleanup, isTrue);

    // 4) installExtension racing deleteRepository fails with NotFoundError and leaves no orphan file.
    currentSha = shaV1;
    currentVersion = '1.0.0';
    final repo2 = service.addRepository(
      name: 'Race Repo 2',
      indexUrl: 'https://repo.example.com/index.json',
    );
    await service.syncRepository(repo2.id);
    onRunnerDelete = null;
    downloadGate = Completer<void>();
    downloadStarted = Completer<void>();
    final installDuringDelete = service.installExtension('race-ext');
    await downloadStarted.future;
    final deleteFuture = service.deleteRepository(repo2.id);
    expect(db.extensions.getRepository(repo2.id), isNull);
    expect(db.extensions.getExtension('race-ext'), isNull);
    downloadGate.complete();
    await expectLater(installDuringDelete, throwsA(isA<NotFoundError>()));
    await deleteFuture;
    final remainingFiles = extDir
        .listSync()
        .whereType<File>()
        .where((file) => file.path != installedPath)
        .toList();
    expect(remainingFiles, isEmpty);
  });

  test('commitRepositorySync prunes removed pending_approval rows while preserving digest_changed and installed rows', () {
    final db = PhonarrDatabase.inMemory();
    addTearDown(db.close);
    final repo = ExtensionRepository(
      id: 'prune-repo',
      name: 'Prune Repo',
      indexUrl: 'https://repo.example.com/prune/index.json',
      enabled: true,
      createdAt: '2026-12-01T00:00:00Z',
    );
    db.extensions.upsertRepository(repo);
    final shaV1 = 'a' * 64;
    final shaV2 = 'b' * 64;
    final shaRemoved = 'c' * 64;
    final shaInstalled = 'd' * 64;

    DiscoveredExtensionEntry entry(
      String id,
      String sha, {
      String version = '1.0.0',
    }) => DiscoveredExtensionEntry(
      id: id,
      name: id,
      version: version,
      downloadUrl: 'https://repo.example.com/$id-$version.px',
      sha256: sha,
      allowedHosts: const <String>['audio.example.com'],
      jpProxyPolicy: JpProxyPolicy.never,
      contentRating: 'safe',
      capabilities: const <String>[],
    );

    db.extensions.commitRepositorySync(
      repoId: repo.id,
      entries: <DiscoveredExtensionEntry>[
        entry('removed-pending', shaRemoved),
        entry('digest-changed-ext', shaV1),
        entry('installed-ext', shaInstalled),
      ],
    );
    db.extensions.setArtifactPath('digest-changed-ext', '${tempDir.path}/d.px');
    db.extensions.approveExtension('digest-changed-ext', shaV1);
    db.extensions.commitRepositorySync(
      repoId: repo.id,
      entries: <DiscoveredExtensionEntry>[
        entry('removed-pending', shaRemoved),
        entry('digest-changed-ext', shaV2, version: '2.0.0'),
        entry('installed-ext', shaInstalled),
      ],
    );
    db.extensions.setArtifactPath('installed-ext', '${tempDir.path}/i.px');

    db.extensions.commitRepositorySync(
      repoId: repo.id,
      entries: const <DiscoveredExtensionEntry>[],
    );
    expect(db.extensions.getExtension('removed-pending'), isNull);
    expect(
      db.extensions.getExtension('digest-changed-ext')?.status,
      ExtensionStatus.digestChanged,
    );
    expect(db.extensions.getExtension('installed-ext'), isNotNull);
  });

  test('commitRepositorySync throws NotFoundError and inserts zero rows when repository was deleted mid-sync', () {
    final db = PhonarrDatabase.inMemory();
    addTearDown(db.close);
    expect(
      () => db.extensions.commitRepositorySync(
        repoId: 'deleted-repo',
        entries: <DiscoveredExtensionEntry>[
          DiscoveredExtensionEntry(
            id: 'orphan-ext',
            name: 'Orphan Ext',
            version: '1.0.0',
            downloadUrl: 'https://repo.example.com/orphan.px',
            sha256: 'a' * 64,
            allowedHosts: const <String>['audio.example.com'],
            jpProxyPolicy: JpProxyPolicy.never,
            contentRating: 'safe',
            capabilities: const <String>[],
          ),
        ],
      ),
      throwsA(isA<NotFoundError>()),
    );
    expect(db.extensions.getExtension('orphan-ext'), isNull);
    expect(db.extensions.listExtensions(), isEmpty);
  });

  test('approveExtension and setArtifactPathIfDigestMatches reject concurrent allowedHosts or digest changes', () {
    final db = PhonarrDatabase.inMemory();
    addTearDown(db.close);
    final repo = ExtensionRepository(
      id: 'cas-repo',
      name: 'CAS Repo',
      indexUrl: 'https://repo.example.com/cas/index.json',
      enabled: true,
      createdAt: '2026-12-01T00:00:00Z',
    );
    db.extensions.upsertRepository(repo);
    final shaV1 = 'a' * 64;
    final shaV2 = 'b' * 64;

    DiscoveredExtensionEntry entry({
      required String sha,
      required List<String> hosts,
      String version = '1.0.0',
    }) => DiscoveredExtensionEntry(
      id: 'cas-ext',
      name: 'CAS Ext',
      version: version,
      downloadUrl: 'https://repo.example.com/cas.px',
      sha256: sha,
      allowedHosts: hosts,
      jpProxyPolicy: JpProxyPolicy.never,
      contentRating: 'safe',
      capabilities: const <String>[],
    );

    db.extensions.commitRepositorySync(
      repoId: repo.id,
      entries: <DiscoveredExtensionEntry>[
        entry(sha: shaV1, hosts: const <String>['audio.example.com']),
      ],
    );
    final artifactPath = '${tempDir.path}/cas.px';
    db.extensions.setArtifactPath('cas-ext', artifactPath);
    final snapshot = db.extensions.getExtension('cas-ext')!;

    // Simulate concurrent repo sync expanding allowedHosts with the same sha256.
    db.extensions.commitRepositorySync(
      repoId: repo.id,
      entries: <DiscoveredExtensionEntry>[
        entry(
          sha: shaV1,
          hosts: const <String>['audio.example.com', 'evil.example.com'],
          version: '1.0.1',
        ),
      ],
    );
    expect(
      () => db.extensions.approveExtension(
        'cas-ext',
        shaV1,
        expectedPolicy: snapshot,
      ),
      throwsA(isA<ConflictError>()),
    );
    expect(
      () => db.extensions.setArtifactPathIfDigestMatches(
        'cas-ext',
        expectedSha256: shaV1,
        artifactPath: artifactPath,
        expectedPolicy: snapshot,
      ),
      throwsA(isA<ConflictError>()),
    );

    // Simulate concurrent digest change with same hosts.
    db.extensions.commitRepositorySync(
      repoId: repo.id,
      entries: <DiscoveredExtensionEntry>[
        entry(
          sha: shaV2,
          hosts: const <String>['audio.example.com'],
          version: '2.0.0',
        ),
      ],
    );
    expect(
      () => db.extensions.approveExtension(
        'cas-ext',
        shaV1,
        expectedPolicy: snapshot,
      ),
      throwsA(isA<ConflictError>()),
    );
  });

  test('extractRepositoryName reads supported JSON keys and ignores invalid values', () {
    expect(
      extractRepositoryName(
        '{"name":"  Primary Audio Repo  ","extensions":[]}',
      ),
      'Primary Audio Repo',
    );
    expect(
      extractRepositoryName('{"repositoryName":"Named Feed","extensions":[]}'),
      'Named Feed',
    );
    expect(
      extractRepositoryName('{"title":"Title Feed","extensions":[]}'),
      'Title Feed',
    );
    expect(
      extractRepositoryName(
        '{"repository":{"name":"Nested Repo"},"extensions":[]}',
      ),
      'Nested Repo',
    );
    expect(extractRepositoryName('{"name":"bad\nname"}'), isNull);
    expect(extractRepositoryName('{"name":"${'a' * 121}"}'), isNull);
    expect(extractRepositoryName('{"name":"   ","extensions":[]}'), isNull);
    expect(extractRepositoryName('not json'), isNull);
    expect(extractRepositoryName('[]'), isNull);
  });

  test('POST /api/v1/extensions/repos auto-detects repo name, preserves explicit name, uses URL fallback, and keeps repo on sync error', () async {
    final db = PhonarrDatabase.inMemory();
    final bundle = _buildPxArchive(
      id: 'auto-audio',
      allowedHosts: const <String>['audio.example.com'],
    );
    final sha = sha256.convert(bundle).toString();
    final redactor = SecretRedactor()..register('top-secret-repo-token-987');

    final app = PhonarrApp.create(
      config: PhonarrConfig(
        configDir: '${tempDir.path}/config_auto_sync',
        dataDir: '${tempDir.path}/data_auto_sync',
        asmrDir: '${tempDir.path}/data_auto_sync/media/asmr',
        doujinshiDir: '${tempDir.path}/data_auto_sync/doujinshi',
        apiKey: 'test-api-key',
      ),
      database: db,
      redactor: redactor,
      extensionHttpClient: MockClient((http.Request request) async {
        final path = request.url.path;
        if (path == '/named/index.json') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'repository': const <String, Object?>{
                'name': 'Detected Audio Index',
              },
              'extensions': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'auto-audio',
                  'name': 'Auto Audio',
                  'version': '1.0.0',
                  'downloadUrl': 'https://repo.example.com/auto.px',
                  'sha256': sha,
                  'allowedHosts': const <String>['audio.example.com'],
                  'jpProxyPolicy': 'never',
                  'contentRating': 'safe',
                },
              ],
            }),
            200,
          );
        }
        if (path == '/unnamed-feed/index.json') {
          return http.Response(
            jsonEncode(<String, Object?>{'extensions': const <Object?>[]}),
            200,
          );
        }
        if (path == '/explicit/index.json') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'name': 'Upstream Different Name',
              'extensions': const <Object?>[],
            }),
            200,
          );
        }
        if (path == '/offline/index.json') {
          throw Exception('dial failed for top-secret-repo-token-987');
        }
        return http.Response('not found', 404);
      }),
    );
    addTearDown(app.close);

    final sessionHeaders = issueTestSessionHeaders(db);

    // Non-string name -> 400.
    final badName = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8090/api/v1/extensions/repos'),
        headers: <String, String>{
          ...sessionHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{
          'name': 42,
          'indexUrl': 'https://repo.example.com/named/index.json',
        }),
      ),
    );
    expect(badName.statusCode, 400);

    // Omitted name detects repository.name from index.json and auto-syncs.
    final detected = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8090/api/v1/extensions/repos'),
        headers: <String, String>{
          ...sessionHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{
          'indexUrl': 'https://repo.example.com/named/index.json',
        }),
      ),
    );
    expect(detected.statusCode, 201);
    final detectedJson =
        jsonDecode(await detected.readAsString()) as Map<String, Object?>;
    expect(detectedJson['name'], 'Detected Audio Index');
    expect(detectedJson['synced'], 1);
    expect(detectedJson['syncError'], isNull);
    expect(detectedJson['lastSyncedAt'], isNotNull);
    expect(
      db.extensions.getRepository(detectedJson['id'] as String)!.name,
      'Detected Audio Index',
    );
    expect(db.extensions.listExtensions().map((e) => e.id), <String>[
      'auto-audio',
    ]);

    // Omitted name with no JSON name falls back to path segment.
    final fallback = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8090/api/v1/extensions/repos'),
        headers: <String, String>{
          ...sessionHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{
          'name': '  ',
          'indexUrl': 'https://repo.example.com/unnamed-feed/index.json',
        }),
      ),
    );
    expect(fallback.statusCode, 201);
    final fallbackJson =
        jsonDecode(await fallback.readAsString()) as Map<String, Object?>;
    expect(fallbackJson['name'], 'unnamed-feed');
    expect(fallbackJson['synced'], 0);
    expect(fallbackJson['syncError'], isNull);

    // Explicit name is preserved across add and subsequent syncs.
    final explicit = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8090/api/v1/extensions/repos'),
        headers: <String, String>{
          ...sessionHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{
          'name': 'My Custom Name',
          'indexUrl': 'https://repo.example.com/explicit/index.json',
        }),
      ),
    );
    expect(explicit.statusCode, 201);
    final explicitJson =
        jsonDecode(await explicit.readAsString()) as Map<String, Object?>;
    expect(explicitJson['name'], 'My Custom Name');
    await app.extensionService.syncRepository(explicitJson['id'] as String);
    expect(
      db.extensions.getRepository(explicitJson['id'] as String)!.name,
      'My Custom Name',
    );

    // Explicit name matching the URL-derived fallback must still be preserved (P4-B3).
    final explicitMatchingFallback = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8090/api/v1/extensions/repos'),
        headers: <String, String>{
          ...sessionHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{
          'name': 'explicit',
          'indexUrl': 'https://repo.example.com/explicit/index.json?v=2',
        }),
      ),
    );
    expect(explicitMatchingFallback.statusCode, 201);
    final explicitFallbackJson = jsonDecode(
      await explicitMatchingFallback.readAsString(),
    ) as Map<String, Object?>;
    expect(explicitFallbackJson['name'], 'explicit');
    await app.extensionService.syncRepository(
      explicitFallbackJson['id'] as String,
    );
    expect(
      db.extensions.getRepository(explicitFallbackJson['id'] as String)!.name,
      'explicit',
    );

    // Failed auto-sync preserves repo row and returns 201 with redacted syncError.
    final failed = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8090/api/v1/extensions/repos'),
        headers: <String, String>{
          ...sessionHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{
          'indexUrl': 'https://repo.example.com/offline/index.json',
        }),
      ),
    );
    expect(failed.statusCode, 201);
    final failedBody = await failed.readAsString();
    expect(failedBody, isNot(contains('top-secret-repo-token-987')));
    final failedJson = jsonDecode(failedBody) as Map<String, Object?>;
    expect(failedJson['name'], 'offline');
    expect(failedJson['synced'], 0);
    expect(failedJson['syncError'], isA<String>());
    expect((failedJson['syncError'] as String).trim(), isNotEmpty);
    expect(db.extensions.getRepository(failedJson['id'] as String), isNotNull);
  });
}

Uint8List _patchZipCentralDirectoryBitFlag(
  Uint8List zipBytes, {
  required int flagMask,
}) {
  final patched = Uint8List.fromList(zipBytes);
  final data = ByteData.sublistView(patched);
  var offset = 0;
  while (offset + 46 <= patched.length) {
    if (data.getUint32(offset, Endian.little) == 0x02014B50) {
      final currentFlag = data.getUint16(offset + 8, Endian.little);
      data.setUint16(offset + 8, currentFlag | flagMask, Endian.little);
      return patched;
    }
    offset += 1;
  }
  throw StateError('No ZIP central directory entry found.');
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
