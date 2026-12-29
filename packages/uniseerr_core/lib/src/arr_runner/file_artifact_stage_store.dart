import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;

import '../errors/domain_errors.dart';
import '../files/atomic_fs.dart';
import '../fulfillment/runner_rpc_models.dart';
import '../security/constant_time.dart';
import 'artifact_stage_helpers.dart';
import 'async_serial_queue.dart';
import 'host_policy.dart';

/// Loaded and SHA-256-verified artifact payload returned by
/// [FileArtifactStageStore.load].
@immutable
final class LoadedStagedArtifact<TPayload> {
  const LoadedStagedArtifact({
    required this.stagedId,
    required this.ecosystem,
    required this.artifactId,
    required this.sha256,
    required this.bytes,
    required this.payload,
  });

  final String stagedId;
  final String ecosystem;
  final String artifactId;
  final String sha256;
  final Uint8List bytes;
  final TPayload payload;
}

final class _CachedArtifact<TPayload> {
  const _CachedArtifact({
    required this.sizeBytes,
    required this.sha256Hex,
    required this.payload,
  });

  final int sizeBytes;
  final String sha256Hex;
  final TPayload payload;
}

/// Shared ephemeral on-disk store for SHA-256-verified extension artifacts used
/// by both `inkarr-runner` (`.bin` + `.meta.json` sidecar) and `phonarr-runner`
/// (`.px` + in-memory digest pinning & decoded package cache).
final class FileArtifactStageStore<TPayload> {
  FileArtifactStageStore({
    required this.stageDirectory,
    required this.artifactSuffix,
    required this.validatePayload,
    this.preValidateStage,
    this.persistMetadataSidecar = false,
    this.requireInMemoryDigest = false,
    this.cacheValidatedPayload = false,
    this.lowercaseEcosystem = false,
    this.maxStagedArtifacts = defaultMaxStagedArtifacts,
    this.maxArtifactBytes = defaultMaxArtifactBytes,
  }) {
    if (artifactSuffix.isEmpty || !artifactSuffix.startsWith('.')) {
      throw ArgumentError.value(
        artifactSuffix,
        'artifactSuffix',
        'Must start with "." and be non-empty.',
      );
    }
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
  static const int defaultMaxArtifactBytes = 32 * 1024 * 1024;
  static const int _maxMetadataBytes = 64 * 1024;
  static const String _metadataSuffix = '.meta.json';

  final Directory stageDirectory;
  final String artifactSuffix;
  final FutureOr<TPayload> Function(
    String ecosystem,
    String artifactId,
    Uint8List bytes, {
    required bool verifyPayload,
  })
  validatePayload;
  final void Function(String ecosystem, String artifactId)? preValidateStage;
  final bool persistMetadataSidecar;
  final bool requireInMemoryDigest;
  final bool cacheValidatedPayload;
  final bool lowercaseEcosystem;
  final int maxStagedArtifacts;
  final int maxArtifactBytes;

  final ArtifactStageLock _lock = ArtifactStageLock();
  final Map<String, String> _expectedSha256ById = <String, String>{};
  final Map<String, _CachedArtifact<TPayload>> _payloadCache =
      <String, _CachedArtifact<TPayload>>{};

  /// Verifies integrity and payload policy before atomically writing [request]
  /// with `0600` permissions.
  Future<StageArtifactResponse> stage(StageArtifactRequest request) async {
    final rawEcosystem = validateSafeIdentifier(
      request.ecosystem,
      fieldName: 'ecosystem',
    );
    final ecosystem = lowercaseEcosystem
        ? rawEcosystem.toLowerCase()
        : rawEcosystem;
    final artifactId = validateSafeIdentifier(
      request.artifactId,
      fieldName: 'artifactId',
    );
    final expectedSha256 = validateExpectedSha256Hex(request.expectedSha256);
    preValidateStage?.call(ecosystem, artifactId);

    final bytes = decodeBoundedBase64Artifact(
      request.base64Bytes,
      maxArtifactBytes: maxArtifactBytes,
    );
    final actualSha256 = sha256.convert(bytes).toString().toLowerCase();
    if (!constantTimeEqualsString(actualSha256, expectedSha256)) {
      throw const ForbiddenError('Artifact SHA-256 verification failed.');
    }

    final payload = await validatePayload(
      ecosystem,
      artifactId,
      bytes,
      verifyPayload: true,
    );
    final stagedId = deriveStagedArtifactId(
      ecosystem,
      artifactId,
      actualSha256,
    );

    return _lock.run(() async {
      await stageDirectory.create(recursive: true);

      final canonicalRoot = path.normalize(
        await stageDirectory.resolveSymbolicLinks(),
      );
      final destinationFile = File(
        path.join(canonicalRoot, '$stagedId$artifactSuffix'),
      );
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

      if (persistMetadataSidecar) {
        final metadataFile = File(
          path.join(canonicalRoot, '$stagedId$_metadataSuffix'),
        );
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
      } else {
        await atomicWriteFile(
          destinationFile,
          bytes,
          posixMode: privateFileMode,
        );
      }

      if (requireInMemoryDigest) {
        _expectedSha256ById[stagedId] = actualSha256;
      }
      if (cacheValidatedPayload) {
        _payloadCache[stagedId] = _CachedArtifact<TPayload>(
          sizeBytes: bytes.length,
          sha256Hex: actualSha256,
          payload: payload,
        );
      }
      return StageArtifactResponse(
        stagedId: stagedId,
        sha256: actualSha256,
        sizeBytes: bytes.length,
      );
    });
  }

  /// Loads, re-verifies SHA-256 integrity and metadata, and returns the decoded
  /// payload (reusing the cache when enabled and unchanged).
  Future<LoadedStagedArtifact<TPayload>> load(
    String stagedId, {
    bool verifyPayload = true,
  }) => _lock.run(() async {
    final safeId = validateSafeIdentifier(stagedId, fieldName: 'stagedId');
    if (!await stageDirectory.exists()) {
      _payloadCache.remove(safeId);
      throw NotFoundError('Staged artifact "$safeId" was not found.');
    }
    final canonicalRoot = path.normalize(
      await stageDirectory.resolveSymbolicLinks(),
    );
    final artifactFile = File(
      path.join(canonicalRoot, '$safeId$artifactSuffix'),
    );
    final entityType = await FileSystemEntity.type(
      artifactFile.path,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.link) {
      _payloadCache.remove(safeId);
      throw ForbiddenError('Staged artifact "$safeId" must not be a symlink.');
    }
    if (entityType != FileSystemEntityType.file) {
      _payloadCache.remove(safeId);
      throw NotFoundError('Staged artifact "$safeId" was not found.');
    }

    String? expectedSha256;
    if (requireInMemoryDigest) {
      expectedSha256 = _expectedSha256ById[safeId];
      if (expectedSha256 == null) {
        _payloadCache.remove(safeId);
        throw NotFoundError(
          'Staged artifact "$safeId" is missing expected SHA-256 verification metadata.',
        );
      }
    }

    final bytes = await _readBoundedBytes(
      artifactFile,
      maxBytes: maxArtifactBytes,
      limitMessage: 'Staged artifact "$safeId" exceeds maximum size limit.',
      onExceeded: () => _payloadCache.remove(safeId),
    );
    final actualSha256 = sha256.convert(bytes).toString().toLowerCase();

    var ecosystem = '';
    var artifactId = safeId;
    if (persistMetadataSidecar) {
      final metadata = await _readAndVerifyMetadata(
        canonicalRoot,
        safeId,
        actualSha256,
      );
      ecosystem = metadata.ecosystem;
      artifactId = metadata.artifactId;
      preValidateStage?.call(ecosystem, artifactId);
    } else if (expectedSha256 != null &&
        !constantTimeEqualsString(actualSha256, expectedSha256)) {
      _payloadCache.remove(safeId);
      throw ForbiddenError(
        'Staged artifact "$safeId" SHA-256 verification failed.',
      );
    }

    if (cacheValidatedPayload) {
      final cached = _payloadCache[safeId];
      if (cached != null &&
          cached.sizeBytes == bytes.length &&
          constantTimeEqualsString(cached.sha256Hex, actualSha256)) {
        return LoadedStagedArtifact<TPayload>(
          stagedId: safeId,
          ecosystem: ecosystem,
          artifactId: artifactId,
          sha256: actualSha256,
          bytes: bytes,
          payload: cached.payload,
        );
      }
    }

    final payload = await validatePayload(
      ecosystem,
      artifactId,
      bytes,
      verifyPayload: verifyPayload,
    );
    if (cacheValidatedPayload) {
      _payloadCache[safeId] = _CachedArtifact<TPayload>(
        sizeBytes: bytes.length,
        sha256Hex: actualSha256,
        payload: payload,
      );
    }
    return LoadedStagedArtifact<TPayload>(
      stagedId: safeId,
      ecosystem: ecosystem,
      artifactId: artifactId,
      sha256: actualSha256,
      bytes: bytes,
      payload: payload,
    );
  });

  /// Deletes a staged artifact (including dangling symlinks) and any metadata
  /// sidecar from disk, clearing cached entries.
  Future<void> delete(String stagedId) => _lock.run(() async {
    final safeId = validateSafeIdentifier(stagedId, fieldName: 'stagedId');
    _payloadCache.remove(safeId);
    _expectedSha256ById.remove(safeId);
    if (!await stageDirectory.exists()) {
      throw NotFoundError('Staged artifact "$safeId" was not found.');
    }
    final canonicalRoot = path.normalize(
      await stageDirectory.resolveSymbolicLinks(),
    );
    final artifactPath = path.join(canonicalRoot, '$safeId$artifactSuffix');
    final artifactType = await FileSystemEntity.type(
      artifactPath,
      followLinks: false,
    );
    if (artifactType == FileSystemEntityType.notFound) {
      throw NotFoundError('Staged artifact "$safeId" was not found.');
    }
    await _deleteEntityWithoutFollowingLinks(artifactPath, artifactType);

    if (persistMetadataSidecar) {
      final metadataPath = path.join(canonicalRoot, '$safeId$_metadataSuffix');
      final metadataType = await FileSystemEntity.type(
        metadataPath,
        followLinks: false,
      );
      if (metadataType != FileSystemEntityType.notFound) {
        await _deleteEntityWithoutFollowingLinks(metadataPath, metadataType);
      }
    }
  });

  /// Removes stale entries inside [stageDirectory] without following symlinks.
  Future<int> purgeAll() => _lock.run(() {
    _payloadCache.clear();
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
      if (!name.endsWith(artifactSuffix) || name.startsWith('.')) {
        continue;
      }
      final stem = name.substring(0, name.length - artifactSuffix.length);
      if (stem.isNotEmpty) {
        ids.add(stem);
      }
    }
    ids.sort();
    return List<String>.unmodifiable(ids);
  }

  Future<({String ecosystem, String artifactId})> _readAndVerifyMetadata(
    String canonicalRoot,
    String safeId,
    String actualSha256,
  ) async {
    final metadataFile = File(
      path.join(canonicalRoot, '$safeId$_metadataSuffix'),
    );
    final metadataType = await FileSystemEntity.type(
      metadataFile.path,
      followLinks: false,
    );
    if (metadataType == FileSystemEntityType.link) {
      throw ForbiddenError(
        'Staged artifact metadata for "$safeId" must not be a symlink.',
      );
    }
    if (metadataType != FileSystemEntityType.file) {
      throw ValidationError(
        'Staged artifact metadata for "$safeId" is missing.',
      );
    }
    final metadataBytes = await _readBoundedBytes(
      metadataFile,
      maxBytes: _maxMetadataBytes,
      limitMessage:
          'Staged artifact metadata for "$safeId" exceeds size limit.',
    );
    final String rawMeta;
    try {
      rawMeta = utf8.decode(metadataBytes);
    } on FormatException {
      throw ValidationError('Corrupt metadata for staged artifact "$safeId".');
    }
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
    final rawEco = validateSafeIdentifier(
      recordedEcosystem,
      fieldName: 'ecosystem',
    );
    final ecosystem = lowercaseEcosystem ? rawEco.toLowerCase() : rawEco;
    final artifactId = validateSafeIdentifier(
      recordedArtifactId,
      fieldName: 'artifactId',
    );
    return (ecosystem: ecosystem, artifactId: artifactId);
  }

  static Future<void> _deleteEntityWithoutFollowingLinks(
    String targetPath,
    FileSystemEntityType entityType,
  ) async {
    if (entityType == FileSystemEntityType.link) {
      await Link(targetPath).delete();
      return;
    }
    if (entityType == FileSystemEntityType.directory) {
      await Directory(targetPath).delete(recursive: true);
      return;
    }
    await File(targetPath).delete();
  }

  static Future<Uint8List> _readBoundedBytes(
    File file, {
    required int maxBytes,
    required String limitMessage,
    void Function()? onExceeded,
  }) async {
    final builder = BytesBuilder(copy: false);
    var totalBytes = 0;
    await for (final chunk in file.openRead()) {
      totalBytes += chunk.length;
      if (totalBytes > maxBytes) {
        onExceeded?.call();
        throw ValidationError(limitMessage);
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }
}
