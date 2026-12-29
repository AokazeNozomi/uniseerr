import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';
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
/// artifacts (`.aix` WASM, Paperback/Mangayomi JS, and gated Tachi JAR/APK),
/// backed by [FileArtifactStageStore].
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
    _store = FileArtifactStageStore<void>(
      stageDirectory: stageDirectory,
      artifactSuffix: '.bin',
      persistMetadataSidecar: true,
      lowercaseEcosystem: true,
      maxStagedArtifacts: maxStagedArtifacts,
      maxArtifactBytes: maxArtifactBytes,
      preValidateStage: _enforceJvmPolicy,
      validatePayload: _validateArtifactPayload,
    );
  }

  static const int defaultMaxStagedArtifacts = 64;
  static const int defaultMaxArtifactBytes = 32 * 1024 * 1024;

  final Directory stageDirectory;
  final bool allowJvmExtensions;
  final JvmArtifactStaticScanner jvmScanner;
  final int maxStagedArtifacts;
  final int maxArtifactBytes;
  final int maxZipEntries;
  final int maxZipUncompressedBytes;
  late final FileArtifactStageStore<void> _store;

  /// Verifies integrity, ZIP safety, and JVM policy before atomically
  /// persisting [request] with `0600` permissions.
  Future<StageArtifactResponse> stage(StageArtifactRequest request) =>
      _store.stage(request);

  /// Loads and re-verifies a previously staged artifact from disk.
  ///
  /// Set [verifyJvmPayload] to `false` only when the immediate caller is
  /// guaranteed to run [JvmArtifactStaticScanner.assertSafeAsync] (for example
  /// `InkarrUnisourceHost` calling `GatedTachiLoader.openArtifact`).
  Future<StagedArtifact> loadArtifact(
    String stagedId, {
    bool verifyJvmPayload = true,
  }) async {
    final loaded = await _store.load(stagedId, verifyPayload: verifyJvmPayload);
    return StagedArtifact(
      stagedId: loaded.stagedId,
      ecosystem: loaded.ecosystem,
      artifactId: loaded.artifactId,
      sha256: loaded.sha256,
      bytes: loaded.bytes,
    );
  }

  /// Deletes a staged artifact (including dangling symlinks) and its metadata
  /// sidecar from disk.
  Future<void> delete(String stagedId) => _store.delete(stagedId);

  /// Removes stale entries inside [stageDirectory] without following symlinks.
  Future<int> purgeAll() => _store.purgeAll();

  /// Lists all currently staged artifact identifiers in sorted order.
  Future<List<String>> listStagedIds() => _store.listStagedIds();

  void _enforceJvmPolicy(String ecosystem, String artifactId) {
    if (ecosystem == 'tachi' && !allowJvmExtensions) {
      throw const ForbiddenError(
        'Tachi/Mihon JVM extensions are disabled (ALLOW_JVM_EXTENSIONS=false).',
      );
    }
  }

  Future<void> _validateArtifactPayload(
    String ecosystem,
    String artifactId,
    Uint8List bytes, {
    required bool verifyPayload,
  }) async {
    if (ecosystem == 'tachi') {
      if (verifyPayload) {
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
}
