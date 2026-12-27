import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'px_package_loader.dart';

final class _CachedPackage {
  const _CachedPackage({
    required this.modified,
    required this.sizeBytes,
    required this.sha256Hex,
    required this.package,
  });

  final DateTime modified;
  final int sizeBytes;
  final String sha256Hex;
  final PxPackage package;
}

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

  final Map<String, String> _expectedSha256ById = <String, String>{};
  final Map<String, _CachedPackage> _packageCache = <String, _CachedPackage>{};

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

    final package = loader.loadBytes(bytes);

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
    final stat = await destinationFile.stat();
    _expectedSha256ById[stagedId] = actualSha256;
    _packageCache[stagedId] = _CachedPackage(
      modified: stat.modified,
      sizeBytes: stat.size,
      sha256Hex: actualSha256,
      package: package,
    );
    return StageArtifactResponse(
      stagedId: stagedId,
      sha256: actualSha256,
      sizeBytes: bytes.length,
    );
  }

  /// Loads, re-verifies SHA-256 integrity, and returns a cached or freshly
  /// decoded [PxPackage] for [stagedId].
  Future<PxPackage> loadPackage(String stagedId) async {
    final file = _resolveArtifactFile(stagedId);
    final entityType = await FileSystemEntity.type(
      file.path,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.link) {
      _packageCache.remove(stagedId);
      throw ForbiddenError(
        'Staged artifact "$stagedId" must not be a symlink.',
      );
    }
    if (entityType != FileSystemEntityType.file) {
      _packageCache.remove(stagedId);
      throw NotFoundError('Staged artifact "$stagedId" was not found.');
    }
    final stat = await file.stat();
    if (stat.size > maxArtifactBytes) {
      _packageCache.remove(stagedId);
      throw ValidationError(
        'Staged artifact "$stagedId" exceeds maximum size limit.',
      );
    }

    final bytes = await file.readAsBytes();
    final actualSha256 = sha256.convert(bytes).toString().toLowerCase();
    final expectedSha256 = _expectedSha256ById[stagedId];
    if (expectedSha256 != null &&
        !constantTimeEqualsString(actualSha256, expectedSha256)) {
      _packageCache.remove(stagedId);
      throw ForbiddenError(
        'Staged artifact "$stagedId" SHA-256 verification failed.',
      );
    }

    final cached = _packageCache[stagedId];
    if (cached != null &&
        cached.modified == stat.modified &&
        cached.sizeBytes == stat.size &&
        constantTimeEqualsString(cached.sha256Hex, actualSha256)) {
      return cached.package;
    }

    final package = loader.loadBytes(bytes);
    _packageCache[stagedId] = _CachedPackage(
      modified: stat.modified,
      sizeBytes: stat.size,
      sha256Hex: actualSha256,
      package: package,
    );
    return package;
  }

  /// Deletes a staged `.px` artifact from disk and clears its cache entries.
  Future<void> delete(String stagedId) async {
    final file = _resolveArtifactFile(stagedId);
    _packageCache.remove(stagedId);
    _expectedSha256ById.remove(stagedId);
    if (!await file.exists()) {
      throw NotFoundError('Staged artifact "$stagedId" was not found.');
    }
    await file.delete();
  }

  /// Removes stale entries inside [stageDirectory] without following symlinks.
  Future<int> purgeAll() {
    _packageCache.clear();
    _expectedSha256ById.clear();
    return purgeStageDirectory(stageDirectory);
  }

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
