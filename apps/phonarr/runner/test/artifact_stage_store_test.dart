import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:phonarr_runner/phonarr_runner.dart';
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';
import 'test_zip_builder.dart';

void main() {
  late Directory tempDirectory;

  setUp(() async {
    tempDirectory = await createPackageTestTempDir('phonarr_stage_');
  });

  tearDown(() async {
    if (await tempDirectory.exists()) {
      await tempDirectory.delete(recursive: true);
    }
  });

  test('stages verified .px artifact, lists, loads, and deletes it', () async {
    final store = ArtifactStageStore(stageDirectory: tempDirectory);
    final bytes = buildPxZip(
      manifest: sampleManifest(),
      script: 'function browse() { return { items: [], hasMore: false }; }',
    );
    final digest = sha256.convert(bytes).toString();

    final response = await store.stage(
      StageArtifactRequest(
        ecosystem: 'phonarr',
        artifactId: 'example.audio',
        expectedSha256: digest.toUpperCase(),
        base64Bytes: base64Encode(bytes),
      ),
    );

    expect(response.sha256, equals(digest));
    expect(response.sizeBytes, equals(bytes.length));
    expect(await store.listStagedIds(), equals(<String>[response.stagedId]));

    final loaded = await store.loadPackage(response.stagedId);
    expect(loaded.manifest.id, equals('example.audio'));

    await store.delete(response.stagedId);
    expect(await store.listStagedIds(), isEmpty);
    await expectLater(
      store.loadPackage(response.stagedId),
      throwsA(isA<NotFoundError>()),
    );
  });

  test('rejects SHA-256 mismatch without persisting artifact', () async {
    final store = ArtifactStageStore(stageDirectory: tempDirectory);
    final bytes = buildPxZip(
      manifest: sampleManifest(),
      script: 'function browse() { return { items: [], hasMore: false }; }',
    );
    final wrongDigest = '0' * 64;

    await expectLater(
      store.stage(
        StageArtifactRequest(
          ecosystem: 'phonarr',
          artifactId: 'example.audio',
          expectedSha256: wrongDigest,
          base64Bytes: base64Encode(bytes),
        ),
      ),
      throwsA(isA<ForbiddenError>()),
    );
    expect(await store.listStagedIds(), isEmpty);
  });

  test(
    'rejects invalid SHA-256, invalid base64, and invalid ZIP bytes',
    () async {
      final store = ArtifactStageStore(stageDirectory: tempDirectory);
      final bytes = utf8.encode('not a zip');
      final digest = sha256.convert(bytes).toString();

      await expectLater(
        store.stage(
          StageArtifactRequest(
            ecosystem: 'phonarr',
            artifactId: 'bad',
            expectedSha256: 'short',
            base64Bytes: base64Encode(bytes),
          ),
        ),
        throwsA(isA<ValidationError>()),
      );

      await expectLater(
        store.stage(
          StageArtifactRequest(
            ecosystem: 'phonarr',
            artifactId: 'bad',
            expectedSha256: digest,
            base64Bytes: '***invalid***',
          ),
        ),
        throwsA(isA<ValidationError>()),
      );

      await expectLater(
        store.stage(
          StageArtifactRequest(
            ecosystem: 'phonarr',
            artifactId: 'bad',
            expectedSha256: digest,
            base64Bytes: base64Encode(bytes),
          ),
        ),
        throwsA(isA<ValidationError>()),
      );
      expect(await store.listStagedIds(), isEmpty);
    },
  );

  test('enforces maxStagedArtifacts capacity under concurrent staging and allows idempotent restage', () async {
    final store = ArtifactStageStore(
      stageDirectory: tempDirectory,
      maxStagedArtifacts: 1,
    );
    final firstBytes = buildPxZip(
      manifest: sampleManifest(id: 'ext.one'),
      script: 'function browse() { return { items: [], hasMore: false }; }',
    );
    final secondBytes = buildPxZip(
      manifest: sampleManifest(id: 'ext.two'),
      script: 'function browse() { return { items: [], hasMore: false }; }',
    );

    final firstReq = StageArtifactRequest(
      ecosystem: 'phonarr',
      artifactId: 'ext.one',
      expectedSha256: sha256.convert(firstBytes).toString(),
      base64Bytes: base64Encode(firstBytes),
    );
    final secondReq = StageArtifactRequest(
      ecosystem: 'phonarr',
      artifactId: 'ext.two',
      expectedSha256: sha256.convert(secondBytes).toString(),
      base64Bytes: base64Encode(secondBytes),
    );

    // Concurrent distinct stage calls must serialize and admit only one.
    final results = await Future.wait<Object>(<Future<Object>>[
      store
          .stage(firstReq)
          .then<Object>((res) => res, onError: (Object error) => error),
      store
          .stage(secondReq)
          .then<Object>((res) => res, onError: (Object error) => error),
    ]);
    expect(results.whereType<StageArtifactResponse>(), hasLength(1));
    expect(results.whereType<ConflictError>(), hasLength(1));
    expect(await store.listStagedIds(), hasLength(1));

    // Re-staging the winning artifact succeeds idempotently.
    final winner = results.whereType<StageArtifactResponse>().single;
    final winnerRequest = winner.stagedId.contains('ext.one')
        ? firstReq
        : secondReq;
    await store.stage(winnerRequest);
    expect(await store.listStagedIds(), equals(<String>[winner.stagedId]));
  });

  test('re-verifies staged SHA-256 on load and reuses cached package when unchanged', () async {
    final store = ArtifactStageStore(stageDirectory: tempDirectory);
    final bytes = buildPxZip(
      manifest: sampleManifest(),
      script: 'function browse() { return { items: [], hasMore: false }; }',
    );
    final digest = sha256.convert(bytes).toString();

    final response = await store.stage(
      StageArtifactRequest(
        ecosystem: 'phonarr',
        artifactId: 'cache.audio',
        expectedSha256: digest,
        base64Bytes: base64Encode(bytes),
      ),
    );
    final first = await store.loadPackage(response.stagedId);
    final second = await store.loadPackage(response.stagedId);
    expect(identical(first, second), isTrue);

    final stagedFile = File('${tempDirectory.path}/${response.stagedId}.px');
    await stagedFile.writeAsString('tampered');
    await expectLater(
      store.loadPackage(response.stagedId),
      throwsA(isA<ForbiddenError>()),
    );
    await expectLater(
      store.loadPackage('  ${response.stagedId}  '),
      throwsA(isA<ForbiddenError>()),
    );
  });

  test(
    'returns NotFoundError when staged file lacks expected SHA-256 metadata',
    () async {
      final store = ArtifactStageStore(stageDirectory: tempDirectory);
      final bytes = buildPxZip(
        manifest: sampleManifest(id: 'unstaged.ext'),
        script: 'function browse() { return { items: [], hasMore: false }; }',
      );
      const unstagedId = 'phonarr_unstaged.ext_0123456789ab';
      await File('${tempDirectory.path}/$unstagedId.px').writeAsBytes(bytes);

      await expectLater(
        store.loadPackage(unstagedId),
        throwsA(isA<NotFoundError>()),
      );
    },
  );

  test(
    'serializes concurrent loadPackage and delete without reviving stale cache',
    () async {
      final store = ArtifactStageStore(stageDirectory: tempDirectory);
      final bytes = buildPxZip(
        manifest: sampleManifest(id: 'race.ext'),
        script: 'function browse() { return { items: [], hasMore: false }; }',
      );
      final staged = await store.stage(
        StageArtifactRequest(
          ecosystem: 'phonarr',
          artifactId: 'race.ext',
          expectedSha256: sha256.convert(bytes).toString(),
          base64Bytes: base64Encode(bytes),
        ),
      );

      final results = await Future.wait<Object>(<Future<Object>>[
        store
            .loadPackage('  ${staged.stagedId}  ')
            .then<Object>((pkg) => pkg, onError: (Object error) => error),
        store
            .delete(staged.stagedId)
            .then<Object>((_) => 'deleted', onError: (Object error) => error),
      ]);
      expect(results[1], equals('deleted'));
      expect(results[0], anyOf(isA<PxPackage>(), isA<NotFoundError>()));
      await expectLater(
        store.loadPackage(staged.stagedId),
        throwsA(isA<NotFoundError>()),
      );
    },
  );

  test('delete removes a dangling symlink without following it', () async {
    final store = ArtifactStageStore(stageDirectory: tempDirectory);
    const stagedId = 'phonarr_dangling_0123456789ab';
    final danglingPath = '${tempDirectory.path}/$stagedId.px';
    var created = false;
    try {
      await Link(danglingPath)
          .create('${tempDirectory.path}/missing_target.px');
      created = true;
    } on FileSystemException {
      // Windows without Developer Mode/elevation may disallow symlinks.
    }
    if (!created) {
      return;
    }

    expect(
      await FileSystemEntity.type(danglingPath, followLinks: false),
      FileSystemEntityType.link,
    );
    await store.delete(stagedId);
    expect(
      await FileSystemEntity.type(danglingPath, followLinks: false),
      FileSystemEntityType.notFound,
    );
  });

  test('rejects traversal stagedId on load and delete', () async {
    final store = ArtifactStageStore(stageDirectory: tempDirectory);
    await expectLater(
      store.loadPackage('../secret'),
      throwsA(isA<ValidationError>()),
    );
    await expectLater(
      store.delete('../secret'),
      throwsA(isA<ValidationError>()),
    );
  });
}
