import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/uniseerr_core.dart';

import 'host_policy.dart';
import 'px_package_loader.dart';

final RegExp _sha256HexPattern = RegExp(r'^[0-9a-fA-F]{64}$');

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
    final expectedSha256 = request.expectedSha256.trim().toLowerCase();
    if (!_sha256HexPattern.hasMatch(expectedSha256)) {
      throw const ValidationError(
        'expectedSha256 must be a 64-character hexadecimal SHA-256 digest.',
      );
    }

    final bytes = _decodeBoundedBase64(request.base64Bytes);
    final actualSha256 = sha256.convert(bytes).toString().toLowerCase();
    if (!constantTimeEqualsString(actualSha256, expectedSha256)) {
      throw const ForbiddenError('Artifact SHA-256 verification failed.');
    }

    loader.loadBytes(bytes);

    final stagedId = _deriveStagedId(ecosystem, artifactId, actualSha256);
    await stageDirectory.create(recursive: true);

    final destinationPath = resolvePathWithinRoot(
      stageDirectory,
      '$stagedId.px',
    );
    final destinationFile = File(destinationPath);
    final alreadyExists =
        FileSystemEntity.typeSync(destinationPath, followLinks: false) ==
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
  Future<int> purgeAll() async {
    if (!await stageDirectory.exists()) {
      return 0;
    }
    var removed = 0;
    await for (final entity in stageDirectory.list(
      recursive: false,
      followLinks: false,
    )) {
      try {
        await entity.delete(recursive: true);
        removed += 1;
      } on FileSystemException {
        // Best-effort startup cleanup.
      }
    }
    return removed;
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
      final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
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

  Uint8List _decodeBoundedBase64(String rawBase64) {
    final compact = rawBase64.trim();
    if (compact.isEmpty) {
      throw const ValidationError('Artifact base64Bytes must not be empty.');
    }
    final maxBase64Length = ((maxArtifactBytes + 2) ~/ 3) * 4 + 16;
    if (compact.length > maxBase64Length) {
      throw ValidationError(
        'Artifact exceeds maximum allowed size of $maxArtifactBytes bytes.',
      );
    }
    final Uint8List decoded;
    try {
      decoded = base64Decode(compact);
    } on FormatException {
      throw const ValidationError('Artifact base64Bytes is not valid base64.');
    }
    if (decoded.isEmpty) {
      throw const ValidationError('Artifact payload is empty.');
    }
    if (decoded.length > maxArtifactBytes) {
      throw ValidationError(
        'Artifact exceeds maximum allowed size of $maxArtifactBytes bytes.',
      );
    }
    return decoded;
  }

  File _resolveArtifactFile(String rawStagedId) {
    final stagedId = validateSafeIdentifier(rawStagedId, fieldName: 'stagedId');
    final resolvedPath = resolvePathWithinRoot(stageDirectory, '$stagedId.px');
    return File(resolvedPath);
  }

  String _deriveStagedId(
    String ecosystem,
    String artifactId,
    String sha256HexDigest,
  ) {
    final digestPrefix = sha256HexDigest.substring(0, 12);
    final maxPrefixLength = 128 - digestPrefix.length - 1;
    final rawPrefix = '${ecosystem}_$artifactId';
    final safePrefix = rawPrefix.length <= maxPrefixLength
        ? rawPrefix
        : rawPrefix.substring(0, maxPrefixLength);
    final candidate = '${safePrefix}_$digestPrefix';
    return validateSafeIdentifier(candidate, fieldName: 'stagedId');
  }
}
