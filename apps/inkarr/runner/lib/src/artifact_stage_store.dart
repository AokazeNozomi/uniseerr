import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'jvm_artifact_static_scanner.dart';

/// Verified artifact loaded from [ArtifactStageStore].
@immutable
final class StagedArtifact {
  const StagedArtifact({
    required this.stagedId,
    required this.ecosystem,
    required this.artifactId,
    required this.sha256,
    required this.bytes,
  });

  final String stagedId;
  final String ecosystem;
  final String artifactId;
  final String sha256;
  final Uint8List bytes;
}

/// Ephemeral on-disk store for SHA-256-verified multi-ecosystem extension
/// artifacts (`.aix` WASM, Paperback/Mangayomi JS, and gated Tachi JAR/APK).
final class ArtifactStageStore {
  ArtifactStageStore({
    required this.stageDirectory,
    this.allowJvmExtensions = false,
    this.jvmScanner = const JvmArtifactStaticScanner(),
    this.maxStagedArtifacts = defaultMaxStagedArtifacts,
    this.maxArtifactBytes = defaultMaxArtifactBytes,
    this.maxZipEntries = JvmArtifactStaticScanner.defaultMaxEntries,
    this.maxZipUncompressedBytes =
        JvmArtifactStaticScanner.defaultMaxUncompressedBytes,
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
    if (maxZipEntries <= 0) {
      throw ArgumentError.value(maxZipEntries, 'maxZipEntries', 'Must be > 0.');
    }
    if (maxZipUncompressedBytes <= 0) {
      throw ArgumentError.value(
        maxZipUncompressedBytes,
        'maxZipUncompressedBytes',
        'Must be > 0.',
      );
    }
  }

  static const int defaultMaxStagedArtifacts = 64;
  static const int defaultMaxArtifactBytes = 32 * 1024 * 1024;
  static const String _artifactSuffix = '.bin';
  static const String _metadataSuffix = '.meta.json';

  final Directory stageDirectory;
  final bool allowJvmExtensions;
  final JvmArtifactStaticScanner jvmScanner;
  final int maxStagedArtifacts;
  final int maxArtifactBytes;
  final int maxZipEntries;
  final int maxZipUncompressedBytes;
  final ArtifactStageLock _lock = ArtifactStageLock();

  /// Verifies integrity, ZIP safety, and JVM policy before atomically
  /// persisting [request] with `0600` permissions.
  Future<StageArtifactResponse> stage(StageArtifactRequest request) async {
    final ecosystem = validateSafeIdentifier(
      request.ecosystem,
      fieldName: 'ecosystem',
    ).toLowerCase();
    final artifactId = validateSafeIdentifier(
      request.artifactId,
      fieldName: 'artifactId',
    );
    final expectedSha256 = validateExpectedSha256Hex(request.expectedSha256);
    if (ecosystem == 'tachi' && !allowJvmExtensions) {
      throw const ForbiddenError(
        'Tachi/Mihon JVM extensions are disabled (ALLOW_JVM_EXTENSIONS=false).',
      );
    }

    final bytes = decodeBoundedBase64Artifact(
      request.base64Bytes,
      maxArtifactBytes: maxArtifactBytes,
    );
    final actualSha256 = sha256.convert(bytes).toString().toLowerCase();
    if (!constantTimeEqualsString(actualSha256, expectedSha256)) {
      throw const ForbiddenError('Artifact SHA-256 verification failed.');
    }

    await _validateArtifactPayload(ecosystem, bytes);

    final stagedId = deriveStagedArtifactId(
      ecosystem,
      artifactId,
      actualSha256,
    );
    return _lock.run(() async {
      await stageDirectory.create(recursive: true);

      final destinationFile = _resolveFile(stagedId, _artifactSuffix);
      final metadataFile = _resolveFile(stagedId, _metadataSuffix);
      final alreadyExists =
          await FileSystemEntity.type(
            destinationFile.path,
            followLinks: false,
          ) ==
          FileSystemEntityType.file;
      if (!alreadyExists) {
        final currentIds = await listStagedIds();
        if (currentIds.length >= maxStagedArtifacts) {
          throw ConflictError(
            'Artifact stage store reached maximum capacity ($maxStagedArtifacts).',
          );
        }
      }

      final metadataJson = jsonEncode(<String, Object?>{
        'stagedId': stagedId,
        'ecosystem': ecosystem,
        'artifactId': artifactId,
        'sha256': actualSha256,
        'sizeBytes': bytes.length,
      });
      await atomicWriteFile(
        metadataFile,
        utf8.encode(metadataJson),
        posixMode: privateFileMode,
      );
      try {
        await atomicWriteFile(
          destinationFile,
          bytes,
          posixMode: privateFileMode,
        );
      } catch (_) {
        try {
          if (!alreadyExists && await metadataFile.exists()) {
            await metadataFile.delete();
          }
        } on FileSystemException {
          // Best-effort rollback when artifact write fails.
        }
        rethrow;
      }

      return StageArtifactResponse(
        stagedId: stagedId,
        sha256: actualSha256,
        sizeBytes: bytes.length,
      );
    });
  }

  /// Loads and re-verifies a previously staged artifact from disk.
  ///
  /// Set [verifyJvmPayload] to `false` only when the immediate caller is
  /// guaranteed to run [JvmArtifactStaticScanner.assertSafeAsync] (for example
  /// `InkarrUnisourceHost` calling `GatedTachiLoader.openArtifact`).
  Future<StagedArtifact> loadArtifact(
    String stagedId, {
    bool verifyJvmPayload = true,
  }) async {
    final safeId = validateSafeIdentifier(stagedId, fieldName: 'stagedId');
    final artifactFile = _resolveFile(safeId, _artifactSuffix);
    if (!await artifactFile.exists()) {
      throw NotFoundError('Staged artifact "$safeId" was not found.');
    }
    final length = await artifactFile.length();
    if (length > maxArtifactBytes) {
      throw ValidationError(
        'Staged artifact "$safeId" exceeds maximum size limit.',
      );
    }

    final bytes = await artifactFile.readAsBytes();
    final actualSha256 = sha256.convert(bytes).toString().toLowerCase();

    final metadataFile = _resolveFile(safeId, _metadataSuffix);
    if (!await metadataFile.exists()) {
      throw ValidationError(
        'Staged artifact metadata for "$safeId" is missing.',
      );
    }
    final rawMeta = await metadataFile.readAsString();
    final Object? decoded;
    try {
      decoded = jsonDecode(rawMeta);
    } on FormatException {
      throw ValidationError('Corrupt metadata for staged artifact "$safeId".');
    }
    final Map<String, Object?> meta;
    try {
      meta = requireStringKeyMap(decoded, 'metadata');
    } on FormatException {
      throw ValidationError('Corrupt metadata for staged artifact "$safeId".');
    }
    final recordedEcosystem = meta['ecosystem'];
    final recordedArtifactId = meta['artifactId'];
    final recordedSha256 = meta['sha256'];
    if (recordedEcosystem is! String ||
        recordedArtifactId is! String ||
        recordedSha256 is! String) {
      throw ValidationError('Corrupt metadata for staged artifact "$safeId".');
    }
    if (!constantTimeEqualsString(
      actualSha256,
      recordedSha256.trim().toLowerCase(),
    )) {
      throw const ForbiddenError(
        'Staged artifact failed SHA-256 re-verification.',
      );
    }
    final ecosystem = validateSafeIdentifier(
      recordedEcosystem,
      fieldName: 'ecosystem',
    ).toLowerCase();
    final artifactId = validateSafeIdentifier(
      recordedArtifactId,
      fieldName: 'artifactId',
    );

    if (ecosystem == 'tachi' && !allowJvmExtensions) {
      throw const ForbiddenError(
        'Tachi/Mihon JVM extensions are disabled (ALLOW_JVM_EXTENSIONS=false).',
      );
    }
    await _validateArtifactPayload(
      ecosystem,
      bytes,
      verifyJvmPayload: verifyJvmPayload,
    );

    return StagedArtifact(
      stagedId: safeId,
      ecosystem: ecosystem,
      artifactId: artifactId,
      sha256: actualSha256,
      bytes: bytes,
    );
  }

  /// Deletes a staged artifact and its metadata sidecar from disk.
  Future<void> delete(String stagedId) => _lock.run(() async {
    final safeId = validateSafeIdentifier(stagedId, fieldName: 'stagedId');
    final artifactFile = _resolveFile(safeId, _artifactSuffix);
    if (!await artifactFile.exists()) {
      throw NotFoundError('Staged artifact "$safeId" was not found.');
    }
    await artifactFile.delete();

    final metadataFile = _resolveFile(safeId, _metadataSuffix);
    if (await metadataFile.exists()) {
      await metadataFile.delete();
    }
  });

  /// Removes stale entries inside [stageDirectory] without following symlinks.
  Future<int> purgeAll() =>
      _lock.run(() => purgeStageDirectory(stageDirectory));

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
      if (!name.endsWith(_artifactSuffix) || name.startsWith('.')) {
        continue;
      }
      final stem = name.substring(0, name.length - _artifactSuffix.length);
      if (stem.isNotEmpty) {
        ids.add(stem);
      }
    }
    ids.sort();
    return List<String>.unmodifiable(ids);
  }

  Future<void> _validateArtifactPayload(
    String ecosystem,
    Uint8List bytes, {
    bool verifyJvmPayload = true,
  }) async {
    if (ecosystem == 'tachi') {
      if (verifyJvmPayload) {
        await jvmScanner.assertSafeAsync(bytes);
      }
      return;
    }
    if (ecosystem == 'aidoku' || looksLikeZipArchive(bytes)) {
      preflightZipCentralDirectory(
        bytes,
        maxEntries: maxZipEntries,
        maxUncompressedBytes: maxZipUncompressedBytes,
        label: ecosystem,
      );
    }
  }

  File _resolveFile(String stagedId, String suffix) {
    final safeId = validateSafeIdentifier(stagedId, fieldName: 'stagedId');
    final resolvedPath = resolvePathWithinRoot(
      stageDirectory,
      '$safeId$suffix',
    );
    return File(resolvedPath);
  }
}
