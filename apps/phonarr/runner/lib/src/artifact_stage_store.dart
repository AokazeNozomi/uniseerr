import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'px_package_loader.dart';

final class _CachedPackage {
  const _CachedPackage({
    required this.sizeBytes,
    required this.sha256Hex,
    required this.package,
  });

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

  final ArtifactStageLock _lock = ArtifactStageLock();
  final Map<String, String> _expectedSha256ById = <String, String>{};
  final Map<String, _CachedPackage> _packageCache = <String, _CachedPackage>{};

  /// Verifies integrity and `.px` package policy before persisting [request].
  Future<StageArtifactResponse> stage(
    StageArtifactRequest request,
  ) => _lock.run(() async {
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
    _expectedSha256ById[stagedId] = actualSha256;
    _packageCache[stagedId] = _CachedPackage(
      sizeBytes: bytes.length,
      sha256Hex: actualSha256,
      package: package,
    );
    return StageArtifactResponse(
      stagedId: stagedId,
      sha256: actualSha256,
      sizeBytes: bytes.length,
    );
  });

  /// Loads, re-verifies SHA-256 integrity, and returns a cached or freshly
  /// decoded [PxPackage] for [stagedId].
  Future<PxPackage> loadPackage(String stagedId) => _lock.run(() async {
    final safeId = validateSafeIdentifier(stagedId, fieldName: 'stagedId');
    final file = File(resolvePathWithinRoot(stageDirectory, '$safeId.px'));
    final entityType = await FileSystemEntity.type(
      file.path,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.link) {
      _packageCache.remove(safeId);
      throw ForbiddenError('Staged artifact "$safeId" must not be a symlink.');
    }
    if (entityType != FileSystemEntityType.file) {
      _packageCache.remove(safeId);
      throw NotFoundError('Staged artifact "$safeId" was not found.');
    }

    final expectedSha256 = _expectedSha256ById[safeId];
    if (expectedSha256 == null) {
      _packageCache.remove(safeId);
      throw ForbiddenError(
        'Staged artifact "$safeId" is missing expected SHA-256 verification metadata.',
      );
    }

    final bytes = await _readBoundedArtifactBytes(file, safeId);
    final actualSha256 = sha256.convert(bytes).toString().toLowerCase();
    if (!constantTimeEqualsString(actualSha256, expectedSha256)) {
      _packageCache.remove(safeId);
      throw ForbiddenError(
        'Staged artifact "$safeId" SHA-256 verification failed.',
      );
    }

    final cached = _packageCache[safeId];
    if (cached != null &&
        cached.sizeBytes == bytes.length &&
        constantTimeEqualsString(cached.sha256Hex, actualSha256)) {
      return cached.package;
    }

    final package = loader.loadBytes(bytes);
    _packageCache[safeId] = _CachedPackage(
      sizeBytes: bytes.length,
      sha256Hex: actualSha256,
      package: package,
    );
    return package;
  });

  /// Deletes a staged `.px` artifact (including dangling symlinks) from disk
  /// and clears its cache entries.
  Future<void> delete(String stagedId) => _lock.run(() async {
    final safeId = validateSafeIdentifier(stagedId, fieldName: 'stagedId');
    _packageCache.remove(safeId);
    _expectedSha256ById.remove(safeId);
    if (!await stageDirectory.exists()) {
      throw NotFoundError('Staged artifact "$safeId" was not found.');
    }
    final canonicalRoot = path.normalize(
      await stageDirectory.resolveSymbolicLinks(),
    );
    final candidatePath = path.join(canonicalRoot, '$safeId.px');
    final entityType = await FileSystemEntity.type(
      candidatePath,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.notFound) {
      throw NotFoundError('Staged artifact "$safeId" was not found.');
    }
    if (entityType == FileSystemEntityType.link) {
      await Link(candidatePath).delete();
      return;
    }
    if (entityType == FileSystemEntityType.directory) {
      await Directory(candidatePath).delete(recursive: true);
      return;
    }
    await File(candidatePath).delete();
  });

  /// Removes stale entries inside [stageDirectory] without following symlinks.
  Future<int> purgeAll() => _lock.run(() {
    _packageCache.clear();
    _expectedSha256ById.clear();
    return purgeStageDirectory(stageDirectory);
  });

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

  Future<Uint8List> _readBoundedArtifactBytes(
    File file,
    String stagedId,
  ) async {
    final builder = BytesBuilder(copy: false);
    var totalBytes = 0;
    await for (final chunk in file.openRead()) {
      totalBytes += chunk.length;
      if (totalBytes > maxArtifactBytes) {
        _packageCache.remove(stagedId);
        throw ValidationError(
          'Staged artifact "$stagedId" exceeds maximum size limit.',
        );
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }
}
