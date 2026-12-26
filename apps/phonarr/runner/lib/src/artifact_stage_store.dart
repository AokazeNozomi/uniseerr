import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'px_package_loader.dart';

/// Ephemeral on-disk store for SHA-256-verified `.px` extension artifacts.
final class ArtifactStageStore {
  ArtifactStageStore({
    required this.stageDirectory,
    this.loader = const PxPackageLoader(),
    this.maxStagedArtifacts = defaultMaxStagedArtifacts,
    this.maxArtifactBytes = PxPackageLoader.defaultMaxUncompressedBytes,
  }) {
    if (maxStagedArtifacts <= 0) {
      throw ArgumentError.value(
        maxStagedArtifacts,
        'maxStagedArtifacts',
        'Must be > 0.',
      );
    }
    if (maxArtifactBytes <= 0) {
      throw ArgumentError.value(
        maxArtifactBytes,
        'maxArtifactBytes',
        'Must be > 0.',
      );
    }
  }

  static const int defaultMaxStagedArtifacts = 64;

  final Directory stageDirectory;
  final PxPackageLoader loader;
  final int maxStagedArtifacts;
  final int maxArtifactBytes;

  /// Verifies integrity and `.px` package policy before persisting [request].
  Future<StageArtifactResponse> stage(StageArtifactRequest request) async {
    final ecosystem = validateSafeIdentifier(
      request.ecosystem,
      fieldName: 'ecosystem',
    );
    final artifactId = validateSafeIdentifier(
      request.artifactId,
      fieldName: 'artifactId',
    );
    final expectedSha256 = validateExpectedSha256Hex(request.expectedSha256);

    final bytes = decodeBoundedBase64Artifact(
      request.base64Bytes,
      maxArtifactBytes: maxArtifactBytes,
    );
    final actualSha256 = sha256.convert(bytes).toString().toLowerCase();
    if (!constantTimeEqualsString(actualSha256, expectedSha256)) {
      throw const ForbiddenError('Artifact SHA-256 verification failed.');
    }

    loader.loadBytes(bytes);

    final stagedId = deriveStagedArtifactId(
      ecosystem,
      artifactId,
      actualSha256,
    );
    await stageDirectory.create(recursive: true);

    final destinationPath = resolvePathWithinRoot(
      stageDirectory,
      '$stagedId.px',
    );
    final destinationFile = File(destinationPath);
    final alreadyExists =
        await FileSystemEntity.type(destinationPath, followLinks: false) ==
        FileSystemEntityType.file;
    if (!alreadyExists) {
      final currentIds = await listStagedIds();
      if (currentIds.length >= maxStagedArtifacts) {
        throw ConflictError(
          'Artifact stage store reached maximum capacity ($maxStagedArtifacts).',
        );
      }
    }

    await atomicWriteFile(destinationFile, bytes, posixMode: privateFileMode);
    return StageArtifactResponse(
      stagedId: stagedId,
      sha256: actualSha256,
      sizeBytes: bytes.length,
    );
  }

  /// Loads and re-validates a previously staged `.px` package.
  Future<PxPackage> loadPackage(String stagedId) async {
    final file = _resolveArtifactFile(stagedId);
    if (!await file.exists()) {
      throw NotFoundError('Staged artifact "$stagedId" was not found.');
    }
    final length = await file.length();
    if (length > maxArtifactBytes) {
      throw ValidationError(
        'Staged artifact "$stagedId" exceeds maximum size limit.',
      );
    }
    final bytes = await file.readAsBytes();
    return loader.loadBytes(bytes);
  }

  /// Deletes a staged `.px` artifact from disk.
  Future<void> delete(String stagedId) async {
    final file = _resolveArtifactFile(stagedId);
    if (!await file.exists()) {
      throw NotFoundError('Staged artifact "$stagedId" was not found.');
    }
    await file.delete();
  }

  /// Removes stale entries inside [stageDirectory] without following symlinks.
  Future<int> purgeAll() => purgeStageDirectory(stageDirectory);

  /// Lists all currently staged artifact identifiers in sorted order.
  Future<List<String>> listStagedIds() async {
    if (!await stageDirectory.exists()) {
      return const <String>[];
    }
    final ids = <String>[];
    await for (final entity in stageDirectory.list(
      recursive: false,
      followLinks: false,
    )) {
      final type = await FileSystemEntity.type(entity.path, followLinks: false);
      if (type != FileSystemEntityType.file) {
        continue;
      }
      final name = path.basename(entity.path);
      if (!name.endsWith('.px') || name.startsWith('.')) {
        continue;
      }
      final stem = name.substring(0, name.length - 3);
      if (stem.isNotEmpty) {
        ids.add(stem);
      }
    }
    ids.sort();
    return List<String>.unmodifiable(ids);
  }

  File _resolveArtifactFile(String rawStagedId) {
    final stagedId = validateSafeIdentifier(rawStagedId, fieldName: 'stagedId');
    final resolvedPath = resolvePathWithinRoot(stageDirectory, '$stagedId.px');
    return File(resolvedPath);
  }
}
