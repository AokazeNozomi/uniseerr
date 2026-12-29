import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/runner_rpc_client.dart';
import '../domain/inkarr_models.dart';
import '../storage/inkarr_database.dart';

/// Manages multi-ecosystem (`aidoku`, `paperback`, `mangayomi`, `tachi`)
/// extension repositories, artifact downloads, the SQLite SHA-256 TrustGate,
/// runner staging, and non-secret application settings via
/// [ArrExtensionLifecycle].
final class ExtensionService {
  ExtensionService({
    required this.database,
    required this.extensionsDirectory,
    required this.runnerClient,
    http.Client? publicHttpClient,
    SecretRedactor? secretRedactor,
    this.httpsOnly = true,
    this.maxArtifactBytes = defaultMaxArtifactBytes,
    this.clock,
  }) {
    _lifecycle = ArrExtensionLifecycle<ExtensionRepository, InstalledExtension>(
      extensionsDirectory: extensionsDirectory,
      runnerIsConfigured: () => runnerClient.isConfigured,
      stageRunnerArtifact: runnerClient.stageArtifact,
      deleteRunnerArtifact: runnerClient.deleteArtifact,
      listRepositories: database.extensions.listRepositories,
      getRepository: database.extensions.getRepository,
      listExtensions: database.extensions.listExtensions,
      getExtension: database.extensions.getExtension,
      setStatus: database.extensions.setStatus,
      clearArtifactPath: database.extensions.clearArtifactPath,
      updateSettingsRecord: database.extensions.updateSettings,
      extensionIdOf: (extension) => extension.id,
      repoIdOfExtension: (extension) => extension.repoId,
      repoIdOfRepo: (repository) => repository.id,
      repoToJson: (repository) => repository.toJson(),
      extensionStatusOf: (extension) => extension.status,
      extensionSha256Of: (extension) => extension.sha256,
      extensionApprovedSha256Of: (extension) => extension.approvedSha256,
      extensionDownloadUrlOf: (extension) => extension.downloadUrl,
      extensionArtifactPathOf: (extension) => extension.artifactPath,
      extensionSettingsOf: (extension) => extension.settings,
      extensionEcosystemOf: (extension) => extension.ecosystem.wireValue,
      extensionArtifactSuffixOf: (extension) =>
          extension.ecosystem.artifactExtension,
      extensionIsApprovedAndMatched: (extension) =>
          extension.isApprovedAndMatched,
      publicHttpClient: publicHttpClient,
      secretRedactor: secretRedactor,
      httpsOnly: httpsOnly,
      maxArtifactBytes: maxArtifactBytes,
      retryOnTrustDenied: true,
      clock: clock,
    );
  }

  static const int defaultMaxArtifactBytes = 32 * 1024 * 1024;
  static const int maxSettingsNestingDepth =
      ArrExtensionLifecycle.maxSettingsNestingDepth;
  static const int maxRepositoryNameLength =
      ArrExtensionLifecycle.maxRepositoryNameLength;
  // Longest ecosystem prefix ('paperback_'/'mangayomi_') is 10 chars and
  // deriveStagedArtifactId reserves 13 chars ('_' + 12-hex digest) inside 128.
  static final RegExp _safeIdPattern = RegExp(
    r'^[A-Za-z0-9][A-Za-z0-9._-]{0,104}$',
  );

  final InkarrDatabase database;
  final Directory extensionsDirectory;
  final RunnerRpcClient runnerClient;
  final bool httpsOnly;
  final int maxArtifactBytes;
  final DateTime Function()? clock;
  late final ArrExtensionLifecycle<ExtensionRepository, InstalledExtension>
  _lifecycle;

  /// Returns all persisted non-secret application settings.
  Map<String, String> getAppSettings() => database.settings.getAll();

  /// Persists non-secret application setting [updates].
  void saveAppSettings(Map<String, String> updates) {
    final rawInterval = updates['chapterMonitorIntervalDays'];
    if (rawInterval != null) {
      final parsed = int.tryParse(rawInterval.trim());
      if (parsed == null ||
          !allowedChapterMonitorIntervalDays.contains(parsed)) {
        throw const ValidationError(
          'chapterMonitorIntervalDays must be one of 0, 3, 7, 14, or 30.',
        );
      }
    }
    database.settings.setMany(updates);
  }

  /// Registers all existing non-empty secret-like per-extension setting values
  /// with the injected [SecretRedactor].
  void registerStoredSecrets() => _lifecycle.registerStoredSecrets();

  List<ExtensionRepository> listRepositories() => _lifecycle.listRepositories();

  /// Derives a bounded, control-character-free repository display name from
  /// [uri].
  static String deriveRepositoryNameFromUrl(Uri uri) =>
      ArrExtensionLifecycle.deriveRepositoryNameFromUrl(uri);

  /// Returns a single-line, redacted error summary suitable for API responses.
  String formatSafeSyncError(Object error) =>
      _lifecycle.formatSafeSyncError(error);

  /// Registers a new multi-ecosystem extension repository index URL.
  ExtensionRepository addRepository({
    String? name,
    required ExtensionEcosystem ecosystem,
    required String indexUrl,
    String? id,
  }) {
    final validatedUri = _lifecycle.validateRepositoryIndexUrl(indexUrl);
    final resolvedName = ArrExtensionLifecycle.resolveRepositoryName(
      name,
      validatedUri,
    );
    final repoId =
        (id != null && id.trim().isNotEmpty ? id.trim() : null) ??
        sha256Hex('${ecosystem.wireValue}|$validatedUri').substring(0, 16);
    _validateIdentifier(repoId, 'repository id');

    final existingByUrl = database.extensions.getRepositoryByIndexUrl(
      validatedUri.toString(),
    );
    if (existingByUrl != null && existingByUrl.id != repoId) {
      throw ConflictError(
        'Extension repository for "$validatedUri" is already registered.',
      );
    }

    final repository = ExtensionRepository(
      id: repoId,
      name: resolvedName,
      ecosystem: ecosystem,
      indexUrl: validatedUri.toString(),
      enabled: true,
      createdAt: formatSqliteUtcTimestamp(_lifecycle.now()),
    );
    database.extensions.upsertRepository(repository);
    return repository;
  }

  /// Registers a repository and immediately attempts to sync its catalog,
  /// returning a redacted API payload without exposing `database` to routes.
  Future<Map<String, Object?>> addAndSyncRepository({
    String? name,
    required ExtensionEcosystem ecosystem,
    required String indexUrl,
    String? id,
  }) => _lifecycle.addAndSyncRepository(
    add: () => addRepository(
      name: name,
      ecosystem: ecosystem,
      indexUrl: indexUrl,
      id: id,
    ),
    sync: syncRepository,
  );

  Future<void> deleteRepository(String repoId) async {
    final deletedExtensions = database.extensions.deleteRepository(repoId);
    await _lifecycle.cleanupDeletedRepository(deletedExtensions);
  }

  /// Syncs repository catalog metadata through `runnerClient.fetchCatalog` and
  /// enforces TrustGate transitions.
  Future<List<InstalledExtension>> syncRepository(String repoId) async {
    final repository = database.extensions.getRepository(repoId);
    if (repository == null) {
      throw NotFoundError('Extension repository "$repoId" was not found.');
    }
    final validatedUri = validateStrictPublicHttpUrl(
      repository.indexUrl,
      httpsOnly: httpsOnly,
    );
    if (validatedUri == null) {
      throw const ForbiddenError(
        'Repository indexUrl failed outbound URL policy.',
      );
    }

    final catalogEntries = await runnerClient.fetchCatalog(
      ecosystem: repository.ecosystem,
      indexUrl: validatedUri.toString(),
    );

    final validatedEntries = <DiscoveredExtensionInput>[];
    for (final entry in catalogEntries) {
      _validateIdentifier(entry.id, 'extension id');
      final normalizedSha = entry.sha256.trim().toLowerCase();
      if (normalizedSha.isNotEmpty &&
          !ArrExtensionLifecycle.sha256HexPattern.hasMatch(normalizedSha)) {
        throw ValidationError(
          'Extension "${entry.id}" declares an invalid SHA-256 digest.',
        );
      }
      final resolvedDownloadUrl =
          ArrExtensionLifecycle.resolveAndValidateDownloadUrl(
            baseUri: validatedUri,
            rawDownloadUrl: entry.downloadUrl,
            extensionId: entry.id,
            httpsOnly: httpsOnly,
          );
      validatedEntries.add(
        DiscoveredExtensionInput(
          id: entry.id,
          ecosystem: entry.ecosystem,
          name: entry.name,
          version: entry.version,
          downloadUrl: resolvedDownloadUrl.toString(),
          sha256: normalizedSha,
          languages: entry.languages,
          contentRating: entry.contentRating,
          apiFamily: entry.apiFamily,
          allowedHosts: normalizeDeclaredHosts(entry.allowedHosts),
        ),
      );
    }

    final batchResults = database.extensions.syncRepositoryBatch(
      repoId: repoId,
      entries: validatedEntries,
    );
    await _lifecycle.cleanupPostSyncChanges(batchResults);
    return batchResults.map((change) => change.saved).toList(growable: false);
  }

  List<InstalledExtension> listExtensions({ExtensionStatus? status}) =>
      _lifecycle.listRegisteredExtensions(status: status);

  /// Downloads an extension artifact via `PublicHttpClient`, verifies SHA-256
  /// when declared, and writes it with `0600` permissions while keeping it
  /// unapproved until explicit administrator review.
  Future<InstalledExtension> installExtension(String extensionId) =>
      _lifecycle.installExtension(
        extensionId,
        requireDeclaredDigest: false,
        wrapHttpErrors: false,
        persistArtifact:
            ({
              required snapshotBeforeDownload,
              required latestBeforeWrite,
              required artifactPath,
              required actualSha256,
            }) {
              database.extensions.setInstalledArtifact(
                id: extensionId,
                artifactPath: artifactPath,
                sha256: actualSha256,
                expectedDownloadUrl: snapshotBeforeDownload.downloadUrl,
                expectedVersion: snapshotBeforeDownload.version,
                expectedSha256: snapshotBeforeDownload.sha256,
                expectedPolicy: snapshotBeforeDownload,
              );
              return snapshotBeforeDownload.artifactPath;
            },
      );

  /// Explicitly approves an installed extension after constant-time verifying
  /// [expectedSha256] against both the database digest and on-disk bytes.
  Future<InstalledExtension> approveExtension(
    String extensionId, {
    required String expectedSha256,
  }) => _lifecycle.approveExtension(
    extensionId,
    expectedSha256: expectedSha256,
    persistApproval: (extension, actualSha256) {
      database.extensions.approveExtension(
        extensionId,
        actualSha256,
        expectedArtifactPath: extension.artifactPath,
        expectedPolicy: extension,
      );
    },
  );

  /// Disables an extension and removes any staged artifact from the runner.
  Future<InstalledExtension> disableExtension(String extensionId) =>
      _lifecycle.disableExtension(extensionId);

  /// Merges [rawUpdates] into [extensionId]'s settings, enforces nesting depth,
  /// rotates redactor registrations, and unstages runner artifacts when any
  /// secret-like setting value changes.
  Future<InstalledExtension> updateSettings(
    String extensionId,
    Map<String, Object?> rawUpdates,
  ) => _lifecycle.updateSettings(extensionId, rawUpdates);

  /// Enforces the SHA-256 TrustGate and ensures the approved artifact is staged
  /// in `inkarr-runner`, returning the staged artifact ID.
  Future<String> ensureApprovedAndStage(String extensionId) =>
      _lifecycle.ensureApprovedAndStage(
        extensionId,
        beforeStage: _warmCatalogForJsEcosystem,
      );

  /// Evicts any cached staged runner artifact ID for [extensionId].
  void invalidateStagedExtension(String extensionId) =>
      _lifecycle.invalidateStagedExtension(extensionId);

  /// Executes [action] with a verified, staged artifact ID for [extensionId].
  Future<T> withStagedExtension<T>(
    String extensionId,
    Future<T> Function(String stagedId) action,
  ) => _lifecycle.withStagedExtension(
    extensionId,
    action,
    beforeStage: _warmCatalogForJsEcosystem,
  );

  void close() => _lifecycle.close();

  Future<void> _warmCatalogForJsEcosystem(InstalledExtension extension) async {
    if (extension.ecosystem != ExtensionEcosystem.paperback &&
        extension.ecosystem != ExtensionEcosystem.mangayomi) {
      return;
    }
    final repository = database.extensions.getRepository(extension.repoId);
    if (repository == null) {
      return;
    }
    final validatedIndexUrl = validateStrictPublicHttpUrl(
      repository.indexUrl,
      httpsOnly: httpsOnly,
    );
    if (validatedIndexUrl == null) {
      throw const ForbiddenError(
        'Repository indexUrl failed outbound URL policy.',
      );
    }
    await runnerClient.fetchCatalog(
      ecosystem: extension.ecosystem,
      indexUrl: validatedIndexUrl.toString(),
    );
  }

  static void _validateIdentifier(String value, String label) {
    if (!_safeIdPattern.hasMatch(value) || value.contains('..')) {
      throw ValidationError('Invalid $label "$value".');
    }
  }
}
