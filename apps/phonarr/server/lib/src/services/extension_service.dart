import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/runner_rpc_client.dart';
import '../domain/phonarr_models.dart';
import '../storage/phonarr_database.dart';
import 'extension_repository_manifest.dart';

/// Manages external `.px` extension repositories, artifact downloads, the
/// SQLite SHA-256 TrustGate, and staging into `phonarr-runner` via
/// [ArrExtensionLifecycle].
final class ExtensionService {
  ExtensionService({
    required this.database,
    required this.extensionsDirectory,
    required this.runnerClient,
    http.Client? publicHttpClient,
    SecretRedactor? secretRedactor,
    this.httpsOnly = true,
    this.maxPxEntries = defaultMaxPxEntries,
    this.maxPxUncompressedBytes = defaultMaxPxUncompressedBytes,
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
      extensionEcosystemOf: (_) => runnerEcosystem,
      extensionArtifactSuffixOf: (_) => '.px',
      extensionIsApprovedAndMatched: (extension) =>
          extension.isApprovedAndMatched,
      publicHttpClient: publicHttpClient,
      secretRedactor: secretRedactor,
      httpsOnly: httpsOnly,
      maxArtifactBytes: maxPxUncompressedBytes,
      clock: clock,
    );
  }

  static const int defaultMaxPxEntries = 64;
  static const int defaultMaxPxUncompressedBytes = 10 * 1024 * 1024;
  static const int maxSettingsNestingDepth =
      ArrExtensionLifecycle.maxSettingsNestingDepth;
  static const String runnerEcosystem = 'phonarr-px';

  final PhonarrDatabase database;
  final Directory extensionsDirectory;
  final RunnerRpcClient runnerClient;
  final bool httpsOnly;
  final int maxPxEntries;
  final int maxPxUncompressedBytes;
  final DateTime Function()? clock;
  late final ArrExtensionLifecycle<ExtensionRepository, InstalledExtension>
  _lifecycle;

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

  /// Registers a new extension repository index URL.
  ExtensionRepository addRepository({
    String? name,
    required String indexUrl,
    String? id,
  }) {
    final validatedUri = _lifecycle.validateRepositoryIndexUrl(indexUrl);
    final resolvedName = ArrExtensionLifecycle.resolveRepositoryName(
      name,
      validatedUri,
    );
    final normalizedUrl = validatedUri.toString();
    final repoId =
        (id != null && id.trim().isNotEmpty ? id.trim() : null) ??
        sha256Hex(normalizedUrl).substring(0, 16);
    validateExtensionIdentifier(repoId, 'repository id');

    final existingByUrl = database.extensions.getRepositoryByIndexUrl(
      normalizedUrl,
    );
    if (existingByUrl != null && existingByUrl.id != repoId) {
      throw ConflictError(
        'Extension repository indexUrl "$normalizedUrl" is already registered '
        'under "${existingByUrl.id}".',
      );
    }

    final repository = ExtensionRepository(
      id: repoId,
      name: resolvedName,
      indexUrl: normalizedUrl,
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
    required String indexUrl,
    String? id,
  }) {
    final explicitName = name?.trim() ?? '';
    return _lifecycle.addAndSyncRepository(
      add: () => addRepository(
        name: explicitName.isEmpty ? null : explicitName,
        indexUrl: indexUrl,
        id: id,
      ),
      sync: (repoId) =>
          syncRepository(repoId, overwriteNameFromIndex: explicitName.isEmpty),
    );
  }

  Future<void> deleteRepository(String repoId) async {
    final deletedExtensions = database.extensions.deleteRepository(repoId);
    await _lifecycle.cleanupDeletedRepository(deletedExtensions);
  }

  /// Fetches `index.json` for [repoId], validates every entry up front,
  /// commits atomically, and cleans up stale runner/on-disk artifacts.
  Future<List<InstalledExtension>> syncRepository(
    String repoId, {
    bool overwriteNameFromIndex = false,
  }) async {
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

    final response = await _lifecycle.httpGet(
      validatedUri,
      headers: const <String, String>{'accept': 'application/json'},
      operation: 'fetch extension repository index',
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw UpstreamError(
        'Failed to fetch extension repository index (HTTP ${response.statusCode}).',
      );
    }

    final entries = parseRepositoryEntries(
      response.body,
      baseUri: validatedUri,
      httpsOnly: httpsOnly,
    );
    final changes = database.extensions.commitRepositorySync(
      repoId: repoId,
      entries: entries,
    );
    final detectedName = extractRepositoryName(response.body);
    if (detectedName != null &&
        detectedName != repository.name &&
        overwriteNameFromIndex) {
      database.extensions.updateRepositoryName(repoId, detectedName);
    }

    await _lifecycle.cleanupPostSyncChanges(
      changes
          .map((change) => (prior: change.prior, saved: change.saved))
          .toList(growable: false),
    );
    return changes.map((change) => change.saved).toList(growable: false);
  }

  List<InstalledExtension> listExtensions({ExtensionStatus? status}) =>
      _lifecycle.listRegisteredExtensions(status: status);

  /// Downloads and verifies the `.px` artifact (both SHA-256 and embedded
  /// `Payload/source.json` policy fields) into `<CONFIG_DIR>/extensions/`.
  Future<InstalledExtension> installExtension(String extensionId) =>
      _lifecycle.installExtension(
        extensionId,
        requireDeclaredDigest: true,
        wrapHttpErrors: true,
        verifyPayload: (latest, bytes) => verifyPxManifestMatches(
          latest,
          bytes,
          maxPxEntries: maxPxEntries,
          maxPxUncompressedBytes: maxPxUncompressedBytes,
        ),
        persistArtifact:
            ({
              required snapshotBeforeDownload,
              required latestBeforeWrite,
              required artifactPath,
              required actualSha256,
            }) => database.extensions.setArtifactPathIfDigestMatches(
              extensionId,
              expectedSha256: actualSha256,
              artifactPath: artifactPath,
              expectedPolicy: latestBeforeWrite,
            ),
      );

  /// Explicitly approves an installed extension after verifying
  /// [expectedSha256], the on-disk `.px` SHA-256 digest, and the embedded
  /// `Payload/source.json` manifest policy.
  Future<InstalledExtension> approveExtension(
    String extensionId, {
    required String expectedSha256,
  }) => _lifecycle.approveExtension(
    extensionId,
    expectedSha256: expectedSha256,
    verifyPayload: (extension, bytes) => verifyPxManifestMatches(
      extension,
      bytes,
      maxPxEntries: maxPxEntries,
      maxPxUncompressedBytes: maxPxUncompressedBytes,
    ),
    persistApproval: (extension, actualSha256) {
      database.extensions.approveExtension(
        extensionId,
        actualSha256,
        expectedPolicy: extension,
      );
    },
  );

  /// Disables an extension and removes any staged artifact from the runner.
  Future<InstalledExtension> disableExtension(String extensionId) =>
      _lifecycle.disableExtension(extensionId);

  /// Merges [rawUpdates] into [extensionId]'s settings, enforces nesting depth,
  /// rotates redactor registrations, and unstages/resets runner cookies when
  /// any secret-like setting value changes.
  Future<InstalledExtension> updateSettings(
    String extensionId,
    Map<String, Object?> rawUpdates,
  ) => _lifecycle.updateSettings(extensionId, rawUpdates);

  /// Enforces the SHA-256 TrustGate and ensures the approved artifact is staged
  /// in `phonarr-runner`, returning the staged artifact ID.
  Future<String> ensureApprovedAndStage(String extensionId) =>
      _lifecycle.ensureApprovedAndStage(extensionId);

  /// Evicts any cached staged runner artifact ID for [extensionId].
  void invalidateStagedExtension(String extensionId) =>
      _lifecycle.invalidateStagedExtension(extensionId);

  /// Runs [action] with a verified, staged artifact ID for [extensionId].
  Future<T> withStagedExtension<T>(
    String extensionId,
    Future<T> Function(String stagedId) action,
  ) => _lifecycle.withStagedExtension(extensionId, action);

  /// Releases the HTTP client if owned by this service.
  void close() => _lifecycle.close();
}
