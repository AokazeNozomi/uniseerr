import 'dart:io';

import 'package:uniseerr_core/arr_runner.dart';

import 'px_package_loader.dart';

/// Ephemeral on-disk store for SHA-256-verified `.px` extension artifacts,
/// backed by [FileArtifactStageStore] with in-memory digest pinning and
/// decoded package caching.
final class ArtifactStageStore {
  ArtifactStageStore({
    required this.stageDirectory,
    this.loader = const PxPackageLoader(),
    this.maxStagedArtifacts = defaultMaxStagedArtifacts,
    this.maxArtifactBytes = PxPackageLoader.defaultMaxUncompressedBytes,
  }) : _store = FileArtifactStageStore<PxPackage>(
         stageDirectory: stageDirectory,
         artifactSuffix: '.px',
         persistMetadataSidecar: false,
         requireInMemoryDigest: true,
         cacheValidatedPayload: true,
         maxStagedArtifacts: maxStagedArtifacts,
         maxArtifactBytes: maxArtifactBytes,
         validatePayload: (
           ecosystem,
           artifactId,
           bytes, {
           required verifyPayload,
         }) => loader.loadBytes(bytes),
       );

  static const int defaultMaxStagedArtifacts = 64;

  final Directory stageDirectory;
  final PxPackageLoader loader;
  final int maxStagedArtifacts;
  final int maxArtifactBytes;
  final FileArtifactStageStore<PxPackage> _store;

  /// Verifies integrity and `.px` package policy before persisting [request].
  Future<StageArtifactResponse> stage(StageArtifactRequest request) =>
      _store.stage(request);

  /// Loads, re-verifies SHA-256 integrity, and returns a cached or freshly
  /// decoded [PxPackage] for [stagedId].
  Future<PxPackage> loadPackage(String stagedId) async =>
      (await _store.load(stagedId)).payload;

  /// Deletes a staged `.px` artifact (including dangling symlinks) from disk
  /// and clears its cache entries.
  Future<void> delete(String stagedId) => _store.delete(stagedId);

  /// Removes stale entries inside [stageDirectory] without following symlinks.
  Future<int> purgeAll() => _store.purgeAll();

  /// Lists all currently staged artifact identifiers in sorted order.
  Future<List<String>> listStagedIds() => _store.listStagedIds();
}
