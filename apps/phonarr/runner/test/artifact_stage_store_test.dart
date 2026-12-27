import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:phonarr_runner/phonarr_runner.dart';
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_zip_builder.dart';

void main() {
  late Directory tempDirectory;

  setUp(() async {
    tempDirectory = await Directory.systemTemp.createTemp('phonarr_stage_');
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

  test(
    'enforces maxStagedArtifacts capacity and allows idempotent restage',
    () async {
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

      await store.stage(
        StageArtifactRequest(
          ecosystem: 'phonarr',
          artifactId: 'ext.one',
          expectedSha256: sha256.convert(firstBytes).toString(),
          base64Bytes: base64Encode(firstBytes),
        ),
      );

      // Re-staging the identical artifact succeeds.
      await store.stage(
        StageArtifactRequest(
          ecosystem: 'phonarr',
          artifactId: 'ext.one',
          expectedSha256: sha256.convert(firstBytes).toString(),
          base64Bytes: base64Encode(firstBytes),
        ),
      );

      // Staging a second distinct artifact hits capacity limit.
      await expectLater(
        store.stage(
          StageArtifactRequest(
            ecosystem: 'phonarr',
            artifactId: 'ext.two',
            expectedSha256: sha256.convert(secondBytes).toString(),
            base64Bytes: base64Encode(secondBytes),
          ),
        ),
        throwsA(isA<ConflictError>()),
      );
    },
  );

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
