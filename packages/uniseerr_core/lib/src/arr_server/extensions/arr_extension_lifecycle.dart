import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;

import '../../errors/domain_errors.dart';
import '../../files/path_safety.dart';
import '../../fulfillment/runner_rpc_models.dart';
import '../../security/async_serial_queue.dart';
import '../../security/constant_time.dart';
import '../../security/public_http_client.dart';
import '../../security/secret_redactor.dart';
import '../../security/setting_redaction.dart';
import '../../security/url_policy.dart';
import '../storage/arr_records.dart';

/// Shared extension repository validation, SHA-256 TrustGate, artifact
/// download/approval/disable/settings lifecycle, secret-rotation redaction,
/// keyed serialization, and runner staging coordinator for Inkarr and Phonarr.
final class ArrExtensionLifecycle<TRepo, TExt> {
  ArrExtensionLifecycle({
    required this.extensionsDirectory,
    required this.runnerIsConfigured,
    required this.stageRunnerArtifact,
    required this.deleteRunnerArtifact,
    required this.listRepositories,
    required this.getRepository,
    required this.listExtensions,
    required this.getExtension,
    required this.setStatus,
    required this.clearArtifactPath,
    required this.updateSettingsRecord,
    required this.extensionIdOf,
    required this.repoIdOfExtension,
    required this.repoIdOfRepo,
    required this.repoToJson,
    required this.extensionStatusOf,
    required this.extensionSha256Of,
    required this.extensionApprovedSha256Of,
    required this.extensionDownloadUrlOf,
    required this.extensionArtifactPathOf,
    required this.extensionSettingsOf,
    required this.extensionEcosystemOf,
    required this.extensionArtifactSuffixOf,
    required this.extensionIsApprovedAndMatched,
    http.Client? publicHttpClient,
    SecretRedactor? secretRedactor,
    this.httpsOnly = true,
    this.maxArtifactBytes = 32 * 1024 * 1024,
    this.retryOnTrustDenied = false,
    this.clock,
  }) : _publicHttpClient =
           publicHttpClient ??
           PublicHttpClient(
             httpsOnly: httpsOnly,
             maxResponseBytes: maxArtifactBytes,
             maxRedirects: 5,
           ),
       _ownsHttpClient = publicHttpClient == null,
       secretRedactor = secretRedactor ?? SecretRedactor() {
    registerStoredSecrets();
  }

  static const int maxSettingsNestingDepth = 16;
  static const int maxRepositoryNameLength = 120;
  static final RegExp sha256HexPattern = RegExp(r'^[0-9a-f]{64}$');
  static const Set<String> _genericRepoSegments = <String>{
    'index',
    'manifest',
    'repo',
    'repository',
    'extensions',
    'raw',
    'main',
    'master',
  };

  final Directory extensionsDirectory;
  final bool Function() runnerIsConfigured;
  final Future<StageArtifactResponse> Function(StageArtifactRequest request)
  stageRunnerArtifact;
  final Future<void> Function(String stagedId) deleteRunnerArtifact;
  final List<TRepo> Function() listRepositories;
  final TRepo? Function(String repoId) getRepository;
  final List<TExt> Function({ExtensionStatus? status}) listExtensions;
  final TExt? Function(String extensionId) getExtension;
  final void Function(String extensionId, ExtensionStatus status) setStatus;
  final void Function(String extensionId) clearArtifactPath;
  final void Function(String extensionId, Map<String, Object?> settings)
  updateSettingsRecord;
  final String Function(TExt extension) extensionIdOf;
  final String Function(TExt extension) repoIdOfExtension;
  final String Function(TRepo repository) repoIdOfRepo;
  final Map<String, Object?> Function(TRepo repository) repoToJson;
  final ExtensionStatus Function(TExt extension) extensionStatusOf;
  final String Function(TExt extension) extensionSha256Of;
  final String? Function(TExt extension) extensionApprovedSha256Of;
  final String Function(TExt extension) extensionDownloadUrlOf;
  final String? Function(TExt extension) extensionArtifactPathOf;
  final Map<String, Object?> Function(TExt extension) extensionSettingsOf;
  final String Function(TExt extension) extensionEcosystemOf;
  final String Function(TExt extension) extensionArtifactSuffixOf;
  final bool Function(TExt extension) extensionIsApprovedAndMatched;
  final http.Client _publicHttpClient;
  final bool _ownsHttpClient;
  final SecretRedactor secretRedactor;
  final bool httpsOnly;
  final int maxArtifactBytes;
  final bool retryOnTrustDenied;
  final DateTime Function()? clock;

  final Map<String, String> _stagedIds = <String, String>{};
  final KeyedAsyncSerialQueue _mutationQueue = KeyedAsyncSerialQueue();

  /// Current UTC/local timestamp from [clock] (or `DateTime.now`).
  DateTime now() => (clock ?? DateTime.now)();

  /// Serializes mutations targeting [extensionId] in strict FIFO order.
  Future<T> runSerialized<T>(String extensionId, Future<T> Function() action) =>
      _mutationQueue.run(extensionId, action);

  /// Derives a bounded, control-character-free repository display name from
  /// [uri] by selecting the last meaningful path segment before generic index
  /// filenames, falling back to `uri.host`.
  static String deriveRepositoryNameFromUrl(Uri uri) {
    for (var index = uri.pathSegments.length - 1; index >= 0; index--) {
      var segment = uri.pathSegments[index].trim();
      if (segment.toLowerCase().endsWith('.json')) {
        segment = segment.substring(0, segment.length - 5).trim();
      }
      if (segment.isEmpty ||
          containsControlCharacters(segment) ||
          _genericRepoSegments.contains(segment.toLowerCase())) {
        continue;
      }
      return segment.length > maxRepositoryNameLength
          ? segment.substring(0, maxRepositoryNameLength)
          : segment;
    }
    final host = uri.host.trim();
    return host.length > maxRepositoryNameLength
        ? host.substring(0, maxRepositoryNameLength)
        : host;
  }

  /// Validates and resolves an explicit or URL-derived repository display name.
  static String resolveRepositoryName(String? rawName, Uri validatedUri) {
    final explicitName = rawName?.trim() ?? '';
    if (explicitName.isEmpty) {
      return deriveRepositoryNameFromUrl(validatedUri);
    }
    if (explicitName.length > maxRepositoryNameLength ||
        containsControlCharacters(explicitName)) {
      throw const ValidationError(
        'Repository name must be between 1 and 120 characters without control characters.',
      );
    }
    return explicitName;
  }

  /// Resolves and validates an extension download URL against [baseUri] and
  /// public HTTP(S) egress policy.
  static Uri resolveAndValidateDownloadUrl({
    required Uri baseUri,
    required String rawDownloadUrl,
    required String extensionId,
    required bool httpsOnly,
  }) {
    if (rawDownloadUrl.isEmpty ||
        containsControlCharacters(rawDownloadUrl) ||
        rawDownloadUrl.contains(r'\')) {
      throw ValidationError(
        'Extension "$extensionId" declares a disallowed downloadUrl.',
      );
    }
    final trimmed = rawDownloadUrl.trim();
    if (trimmed.isEmpty) {
      throw ValidationError(
        'Extension "$extensionId" declares a disallowed downloadUrl.',
      );
    }
    final Uri resolved;
    try {
      resolved = baseUri.resolve(trimmed);
    } on FormatException {
      throw ValidationError(
        'Extension "$extensionId" declares a malformed downloadUrl.',
      );
    }
    final validated = validateStrictPublicHttpUrl(
      resolved.toString(),
      httpsOnly: httpsOnly,
    );
    if (validated == null) {
      throw ValidationError(
        'Extension "$extensionId" declares a disallowed downloadUrl.',
      );
    }
    return validated;
  }

  /// Returns a single-line, redacted error summary suitable for API responses
  /// without leaking secrets or stack traces.
  String formatSafeSyncError(Object error) {
    final raw = error is DomainError ? error.message : error.toString();
    final redacted = secretRedactor
        .redactString(raw)
        .replaceAll(RegExp(r'[\x00-\x1F\x7F]+'), ' ')
        .trim();
    if (redacted.isEmpty) {
      return 'Failed to sync repository.';
    }
    return redacted.length > 240 ? redacted.substring(0, 240) : redacted;
  }

  /// Registers all existing non-empty secret-like per-extension setting values
  /// with [secretRedactor].
  void registerStoredSecrets() {
    for (final extension in listExtensions()) {
      registerExtensionSecrets(extension);
    }
  }

  /// Registers secret-like values in [extension]'s settings with [secretRedactor].
  void registerExtensionSecrets(TExt extension) {
    for (final secretValue in collectSecretSettingValues(
      extensionSettingsOf(extension),
      maxDepth: maxSettingsNestingDepth,
    )) {
      secretRedactor.register(secretValue);
    }
  }

  /// Lists all extensions while ensuring stored secrets remain registered.
  List<TExt> listRegisteredExtensions({ExtensionStatus? status}) {
    final extensions = listExtensions(status: status);
    for (final extension in extensions) {
      registerExtensionSecrets(extension);
    }
    return extensions;
  }

  /// Validates [indexUrl] and returns the normalized public URI.
  Uri validateRepositoryIndexUrl(String indexUrl) {
    final validatedUri = validateStrictPublicHttpUrl(
      indexUrl,
      httpsOnly: httpsOnly,
    );
    if (validatedUri == null) {
      throw const ValidationError(
        'Repository indexUrl must be a valid public HTTPS URL.',
      );
    }
    return validatedUri;
  }

  /// Adds a repository via [add] and immediately syncs it via [sync], returning
  /// the API payload without exposing raw repository database access to routes.
  Future<Map<String, Object?>> addAndSyncRepository({
    required TRepo Function() add,
    required Future<List<TExt>> Function(String repoId) sync,
  }) async {
    final repository = add();
    final repoId = repoIdOfRepo(repository);
    try {
      final entries = await sync(repoId);
      final updated = getRepository(repoId) ?? repository;
      return <String, Object?>{
        ...repoToJson(updated),
        'synced': entries.length,
      };
    } on Object catch (error) {
      return <String, Object?>{
        ...repoToJson(repository),
        'synced': 0,
        'syncError': formatSafeSyncError(error),
      };
    }
  }

  /// Performs a redacted outbound HTTP GET using the lifecycle's public client.
  Future<http.Response> httpGet(
    Uri uri, {
    Map<String, String>? headers,
    String? operation,
  }) async {
    try {
      return await _publicHttpClient.get(uri, headers: headers);
    } on DomainError {
      rethrow;
    } on Object catch (error) {
      if (operation == null) {
        rethrow;
      }
      throw UpstreamError(
        'Failed to $operation: ${secretRedactor.redactString(error.toString())}',
      );
    }
  }

  /// Unstages and deletes artifact files for all extensions deleted with a
  /// repository, unregistering superseded secret values.
  Future<void> cleanupDeletedRepository(List<TExt> deletedExtensions) async {
    final removedSecrets = <String>{
      for (final extension in deletedExtensions)
        ...collectSecretSettingValues(
          extensionSettingsOf(extension),
          maxDepth: maxSettingsNestingDepth,
        ),
    };
    _unregisterSupersededSecrets(removedSecrets);
    for (final extension in deletedExtensions) {
      final extensionId = extensionIdOf(extension);
      await runSerialized(extensionId, () async {
        await unstageExtensionArtifacts(extension);
        final priorPath = extensionArtifactPathOf(extension);
        final current = getExtension(extensionId);
        final currentPath = current == null
            ? null
            : extensionArtifactPathOf(current);
        final pathStillActive =
            priorPath != null &&
            currentPath != null &&
            path.normalize(currentPath) == path.normalize(priorPath);
        if (!pathStillActive) {
          await deleteArtifactFileQuietly(priorPath);
        }
      });
    }
  }

  /// Cleans up runner artifacts and superseded files after a committed sync.
  Future<void> cleanupPostSyncChanges(
    List<({TExt? prior, TExt saved})> changes,
  ) async {
    for (final change in changes) {
      final prior = change.prior;
      if (prior == null) {
        continue;
      }
      final priorPath = extensionArtifactPathOf(prior);
      final savedPath = extensionArtifactPathOf(change.saved);
      if (extensionStatusOf(change.saved) != ExtensionStatus.digestChanged &&
          (priorPath == null || savedPath != null)) {
        continue;
      }
      final priorId = extensionIdOf(prior);
      await runSerialized(priorId, () async {
        final beforeUnstage = getExtension(priorId);
        final sameApproved =
            beforeUnstage != null &&
            extensionIsApprovedAndMatched(beforeUnstage) &&
            extensionApprovedSha256Of(beforeUnstage) ==
                extensionApprovedSha256Of(prior);
        if (!sameApproved) {
          await unstageExtensionArtifacts(prior);
        }
        // Re-read after awaiting runner unstage so a concurrent reinstall or
        // restore pointing at priorPath is never deleted.
        final current = getExtension(priorId);
        final currentPath = current == null
            ? null
            : extensionArtifactPathOf(current);
        final pathStillActive =
            priorPath != null &&
            currentPath != null &&
            path.normalize(currentPath) == path.normalize(priorPath);
        if (!pathStillActive) {
          await deleteArtifactFileQuietly(priorPath);
        }
      });
    }
  }

  /// Downloads, verifies, writes (`0600`), and CAS-commits an extension
  /// artifact while keeping it unapproved until explicit administrator review.
  Future<TExt> installExtension(
    String extensionId, {
    required bool requireDeclaredDigest,
    required bool wrapHttpErrors,
    void Function(TExt latest, Uint8List bytes)? verifyPayload,
    required String? Function({
      required TExt snapshotBeforeDownload,
      required TExt latestBeforeWrite,
      required String artifactPath,
      required String actualSha256,
    })
    persistArtifact,
  }) => runSerialized(extensionId, () async {
    final extension = requireExtension(extensionId);
    final validatedDownload = validateStrictPublicHttpUrl(
      extensionDownloadUrlOf(extension),
      httpsOnly: httpsOnly,
    );
    if (validatedDownload == null) {
      throw const ForbiddenError(
        'Extension downloadUrl failed outbound URL policy.',
      );
    }

    final response = await httpGet(
      validatedDownload,
      operation: wrapHttpErrors ? 'download extension "$extensionId"' : null,
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw UpstreamError(
        'Failed to download extension "$extensionId" (HTTP ${response.statusCode}).',
      );
    }
    final latestBeforeWrite = requireExtension(extensionId);
    final bytes = response.bodyBytes;
    if (bytes.isEmpty) {
      throw ValidationError('Downloaded extension "$extensionId" is empty.');
    }
    if (bytes.length > maxArtifactBytes) {
      throw ValidationError(
        'Downloaded extension "$extensionId" exceeds size limit ($maxArtifactBytes bytes).',
      );
    }
    final actualSha = sha256.convert(bytes).toString().toLowerCase();
    final declaredSha = extensionSha256Of(latestBeforeWrite);
    if ((requireDeclaredDigest || declaredSha.isNotEmpty) &&
        !constantTimeEqualsString(actualSha, declaredSha)) {
      throw ConflictError(
        'Downloaded extension "$extensionId" SHA-256 mismatch; refusing install.',
      );
    }
    verifyPayload?.call(latestBeforeWrite, bytes);

    await extensionsDirectory.create(recursive: true);
    final suffix = extensionArtifactSuffixOf(latestBeforeWrite);
    final safeFileName = sanitizeFilename(
      '${extensionIdOf(latestBeforeWrite)}-${actualSha.substring(0, 12)}$suffix',
      fallback: 'extension$suffix',
    );
    final targetFile = File(
      await resolvePathWithinRootAsync(extensionsDirectory, safeFileName),
    );
    await atomicWriteFile(targetFile, bytes, posixMode: privateFileMode);

    final String? previousArtifactPath;
    try {
      previousArtifactPath = persistArtifact(
        snapshotBeforeDownload: extension,
        latestBeforeWrite: latestBeforeWrite,
        artifactPath: targetFile.path,
        actualSha256: actualSha,
      );
    } catch (_) {
      final currentAfterConflict = getExtension(extensionId);
      final currentPath = currentAfterConflict == null
          ? null
          : extensionArtifactPathOf(currentAfterConflict);
      if (currentPath == null ||
          path.normalize(currentPath) != path.normalize(targetFile.path)) {
        await deleteArtifactFileQuietly(targetFile.path);
      }
      rethrow;
    }
    if (previousArtifactPath != null &&
        previousArtifactPath.isNotEmpty &&
        path.normalize(previousArtifactPath) !=
            path.normalize(targetFile.path)) {
      await deleteArtifactFileQuietly(previousArtifactPath);
    }
    return requireExtension(extensionId);
  });

  /// Approves [extensionId] after constant-time verifying [expectedSha256],
  /// on-disk bytes, and optional [verifyPayload], deleting tampered artifacts.
  Future<TExt> approveExtension(
    String extensionId, {
    required String expectedSha256,
    void Function(TExt extension, Uint8List bytes)? verifyPayload,
    required void Function(TExt extension, String actualSha256) persistApproval,
  }) => runSerialized(extensionId, () async {
    final normalizedExpected = expectedSha256.trim().toLowerCase();
    if (!sha256HexPattern.hasMatch(normalizedExpected)) {
      throw const ValidationError(
        'expectedSha256 must be a 64-character hex SHA-256 digest.',
      );
    }
    final extension = requireExtension(extensionId);
    final manifestSha = extensionSha256Of(extension);
    if (manifestSha.isEmpty) {
      throw ConflictError(
        'Extension "$extensionId" has no installed digest to approve.',
      );
    }
    if (!constantTimeEqualsString(normalizedExpected, manifestSha)) {
      throw ConflictError(
        'Extension "$extensionId" expectedSha256 does not match the current manifest digest.',
      );
    }
    final bytes = await _readVerifiedArtifactBytes(extension);
    final actualSha = sha256.convert(bytes).toString().toLowerCase();
    if (!constantTimeEqualsString(actualSha, manifestSha) ||
        !constantTimeEqualsString(actualSha, normalizedExpected)) {
      setStatus(extensionId, ExtensionStatus.digestChanged);
      clearArtifactPath(extensionId);
      await deleteArtifactFileQuietly(extensionArtifactPathOf(extension));
      throw ConflictError(
        'Extension "$extensionId" artifact digest changed on disk; cannot approve.',
      );
    }
    verifyPayload?.call(extension, bytes);
    persistApproval(extension, actualSha);
    return requireExtension(extensionId);
  });

  /// Disables [extensionId] and removes any staged artifact from the runner.
  Future<TExt> disableExtension(String extensionId) =>
      runSerialized(extensionId, () async {
        final extension = requireExtension(extensionId);
        setStatus(extensionId, ExtensionStatus.disabled);
        await unstageExtensionArtifacts(extension);
        return requireExtension(extensionId);
      });

  /// Merges [rawUpdates] into [extensionId]'s settings, enforces nesting depth,
  /// rotates redactor registrations, and unstages runner artifacts when any
  /// secret-like value changes.
  Future<TExt> updateSettings(
    String extensionId,
    Map<String, Object?> rawUpdates,
  ) => runSerialized(extensionId, () async {
    _assertSettingsNestingDepth(rawUpdates, 0);
    final existing = requireExtension(extensionId);
    final existingSettings = extensionSettingsOf(existing);
    final previousSecrets = collectSecretSettingValues(
      existingSettings,
      maxDepth: maxSettingsNestingDepth,
    ).toSet();
    final merged = mergeExtensionSettings(
      existingSettings,
      rawUpdates,
      maxDepth: maxSettingsNestingDepth,
    );
    _assertSettingsNestingDepth(merged, 0);
    final secretChanged = _didSecretSettingChange(existingSettings, merged);
    updateSettingsRecord(extensionId, merged);
    for (final secretValue in collectSecretSettingValues(
      merged,
      maxDepth: maxSettingsNestingDepth,
    )) {
      secretRedactor.register(secretValue);
    }
    _unregisterSupersededSecrets(previousSecrets);
    if (secretChanged) {
      await unstageExtensionArtifacts(existing);
    }
    return requireExtension(extensionId);
  });

  /// Enforces the SHA-256 TrustGate and ensures the approved artifact is staged
  /// in the runner sidecar, returning its staged artifact ID.
  Future<String> ensureApprovedAndStage(
    String extensionId, {
    Future<void> Function(TExt extension)? beforeStage,
  }) => runSerialized(extensionId, () async {
    final extension = requireExtension(extensionId);
    final status = extensionStatusOf(extension);
    if (status == ExtensionStatus.pendingApproval) {
      throw ForbiddenError(
        'Extension "$extensionId" is pending administrator approval.',
      );
    }
    if (status == ExtensionStatus.digestChanged) {
      throw ForbiddenError(
        'Extension "$extensionId" digest changed and requires re-approval.',
      );
    }
    if (status == ExtensionStatus.disabled) {
      throw ForbiddenError('Extension "$extensionId" is disabled.');
    }
    final approvedSha = extensionApprovedSha256Of(extension);
    final manifestSha = extensionSha256Of(extension);
    if (approvedSha == null ||
        approvedSha.isEmpty ||
        !constantTimeEqualsString(approvedSha, manifestSha)) {
      setStatus(extensionId, ExtensionStatus.digestChanged);
      throw ForbiddenError(
        'Extension "$extensionId" approved digest does not match manifest.',
      );
    }

    final bytes = await _readVerifiedArtifactBytes(extension);
    final actualSha = sha256.convert(bytes).toString().toLowerCase();
    if (!constantTimeEqualsString(actualSha, approvedSha)) {
      setStatus(extensionId, ExtensionStatus.digestChanged);
      clearArtifactPath(extensionId);
      await unstageQuietly(
        extensionEcosystemOf(extension),
        extensionId,
        approvedSha,
      );
      await deleteArtifactFileQuietly(extensionArtifactPathOf(extension));
      throw ForbiddenError(
        'Extension "$extensionId" artifact bytes no longer match approved SHA-256.',
      );
    }

    final cacheKey = '$extensionId@$approvedSha';
    final cachedStagedId = _stagedIds[cacheKey];
    if (cachedStagedId != null) {
      return cachedStagedId;
    }

    if (beforeStage != null) {
      await beforeStage(extension);
    }

    final staged = await stageRunnerArtifact(
      StageArtifactRequest(
        ecosystem: extensionEcosystemOf(extension),
        artifactId: extensionId,
        expectedSha256: approvedSha,
        base64Bytes: base64Encode(bytes),
      ),
    );

    final latest = getExtension(extensionId);
    final latestApprovedSha = latest == null
        ? null
        : extensionApprovedSha256Of(latest);
    final stillApproved =
        latest != null &&
        extensionIsApprovedAndMatched(latest) &&
        latestApprovedSha != null &&
        constantTimeEqualsString(latestApprovedSha, approvedSha) &&
        constantTimeEqualsString(extensionSha256Of(latest), approvedSha);
    if (!stillApproved) {
      await _deleteStagedArtifactBestEffort(staged.stagedId);
      throw ForbiddenError(
        'Extension "$extensionId" was revoked or modified while staging.',
      );
    }

    _stagedIds[cacheKey] = staged.stagedId;
    return staged.stagedId;
  });

  /// Evicts any cached staged runner artifact ID for [extensionId].
  void invalidateStagedExtension(String extensionId) {
    final prefix = '$extensionId@';
    _stagedIds.removeWhere((key, _) => key.startsWith(prefix));
  }

  /// Executes [action] with a verified, staged artifact ID for [extensionId],
  /// re-verifying and re-staging once on [NotFoundError] (and optionally
  /// `ForbiddenError(code: 'trust_denied')`).
  Future<T> withStagedExtension<T>(
    String extensionId,
    Future<T> Function(String stagedId) action, {
    Future<void> Function(TExt extension)? beforeStage,
  }) async {
    final stagedId = await ensureApprovedAndStage(
      extensionId,
      beforeStage: beforeStage,
    );
    try {
      return await action(stagedId);
    } on NotFoundError {
      invalidateStagedExtension(extensionId);
      final restagedId = await ensureApprovedAndStage(
        extensionId,
        beforeStage: beforeStage,
      );
      return action(restagedId);
    } on ForbiddenError catch (error) {
      if (!retryOnTrustDenied || error.code != 'trust_denied') {
        rethrow;
      }
      invalidateStagedExtension(extensionId);
      final restagedId = await ensureApprovedAndStage(
        extensionId,
        beforeStage: beforeStage,
      );
      return action(restagedId);
    }
  }

  /// Loads [extensionId] and registers its secrets, throwing [NotFoundError]
  /// when absent.
  TExt requireExtension(String extensionId) {
    final extension = getExtension(extensionId);
    if (extension == null) {
      throw NotFoundError('Extension "$extensionId" was not found.');
    }
    registerExtensionSecrets(extension);
    return extension;
  }

  /// Unstages both current and approved digests for [extension].
  Future<void> unstageExtensionArtifacts(TExt extension) async {
    final ecosystem = extensionEcosystemOf(extension);
    final extensionId = extensionIdOf(extension);
    final sha256Hex = extensionSha256Of(extension);
    await unstageQuietly(ecosystem, extensionId, sha256Hex);
    final approvedSha = extensionApprovedSha256Of(extension);
    if (approvedSha != null && approvedSha != sha256Hex) {
      await unstageQuietly(ecosystem, extensionId, approvedSha);
    }
  }

  /// Best-effort unstage for a specific `(ecosystem, extensionId, sha256Hex)`
  /// tuple using [deriveStagedArtifactId] when absent from memory.
  Future<void> unstageQuietly(
    String ecosystem,
    String extensionId,
    String sha256Hex,
  ) async {
    if (sha256Hex.isEmpty) {
      return;
    }
    final cacheKey = '$extensionId@$sha256Hex';
    var stagedId = _stagedIds.remove(cacheKey);
    if (stagedId == null &&
        sha256HexPattern.hasMatch(sha256Hex.toLowerCase())) {
      try {
        stagedId = deriveStagedArtifactId(
          ecosystem,
          extensionId,
          sha256Hex.toLowerCase(),
        );
      } on ValidationError {
        stagedId = null;
      }
    }
    if (stagedId != null) {
      await _deleteStagedArtifactBestEffort(stagedId);
    }
  }

  /// Safely deletes an artifact file strictly inside [extensionsDirectory].
  Future<void> deleteArtifactFileQuietly(String? artifactPath) async {
    if (artifactPath == null || artifactPath.isEmpty) {
      return;
    }
    try {
      final resolved = await _resolveArtifactFileSafely(
        artifactPath,
        throwContext: null,
      );
      await resolved?.delete();
    } on DomainError {
      // Refuse to delete anything outside extensionsDirectory.
    } on FileSystemException {
      // Best-effort cleanup of stale artifact file.
    }
  }

  /// Releases the HTTP client if owned by this lifecycle instance.
  void close() {
    if (_ownsHttpClient) {
      _publicHttpClient.close();
    }
  }

  Future<void> _deleteStagedArtifactBestEffort(String stagedId) async {
    if (!runnerIsConfigured()) {
      return;
    }
    try {
      await deleteRunnerArtifact(stagedId);
    } on DomainError {
      // Best-effort cleanup of stale runner artifact.
    }
  }

  void _unregisterSupersededSecrets(Set<String> candidateSecrets) {
    if (candidateSecrets.isEmpty) {
      return;
    }
    final activeSecrets = <String>{
      for (final extension in listExtensions())
        ...collectSecretSettingValues(
          extensionSettingsOf(extension),
          maxDepth: maxSettingsNestingDepth,
        ),
    };
    for (final secret in candidateSecrets) {
      if (!activeSecrets.contains(secret)) {
        secretRedactor.unregister(secret);
      }
    }
  }

  Future<File?> _resolveArtifactFileSafely(
    String artifactPath, {
    required String? throwContext,
  }) async {
    final entityType = await FileSystemEntity.type(
      artifactPath,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.link) {
      if (throwContext != null) {
        throw ConflictError(
          'Extension "$throwContext" artifact path must not be a symlink.',
        );
      }
      return null;
    }
    final artifactFile = File(artifactPath);
    if (entityType != FileSystemEntityType.file ||
        !await artifactFile.exists()) {
      if (throwContext != null) {
        throw ConflictError(
          'Extension "$throwContext" artifact file is missing on disk.',
        );
      }
      return null;
    }
    final canonicalRoot = await _canonicalizeRoot(extensionsDirectory);
    final canonicalArtifactPath = path.normalize(
      await artifactFile.resolveSymbolicLinks(),
    );
    final relativeArtifactPath = path.relative(
      canonicalArtifactPath,
      from: path.normalize(canonicalRoot.path),
    );
    final resolvedPath = await resolvePathWithinRootAsync(
      canonicalRoot,
      relativeArtifactPath,
    );
    return File(resolvedPath);
  }

  Future<Uint8List> _readVerifiedArtifactBytes(TExt extension) async {
    final artifactPath = extensionArtifactPathOf(extension);
    final extensionId = extensionIdOf(extension);
    if (artifactPath == null || artifactPath.isEmpty) {
      throw ConflictError(
        'Extension "$extensionId" artifact is not installed yet.',
      );
    }
    final file = await _resolveArtifactFileSafely(
      artifactPath,
      throwContext: extensionId,
    );
    return file!.readAsBytes();
  }

  static Future<Directory> _canonicalizeRoot(Directory directory) async {
    if (await directory.exists()) {
      return Directory(await directory.resolveSymbolicLinks());
    }
    return directory.absolute;
  }

  static void _assertSettingsNestingDepth(Object? value, int depth) {
    if (depth > maxSettingsNestingDepth) {
      throw const ValidationError(
        'Extension settings exceed maximum nesting depth of '
        '$maxSettingsNestingDepth.',
      );
    }
    if (value is Map) {
      for (final entry in value.values) {
        _assertSettingsNestingDepth(entry, depth + 1);
      }
    } else if (value is List) {
      for (final item in value) {
        _assertSettingsNestingDepth(item, depth + 1);
      }
    }
  }

  static bool _didSecretSettingChange(
    Map<String, Object?> previous,
    Map<String, Object?> next,
  ) =>
      jsonEncode(_extractSecretProjection(previous, insideSecret: false)) !=
      jsonEncode(_extractSecretProjection(next, insideSecret: false));

  static Object? _extractSecretProjection(
    Object? value, {
    required bool insideSecret,
  }) {
    if (value is Map) {
      final keys = value.keys.whereType<String>().toList()..sort();
      final result = <String, Object?>{};
      for (final key in keys) {
        final childSecret = insideSecret || isSecretLikeSettingKey(key);
        final projected = _extractSecretProjection(
          value[key],
          insideSecret: childSecret,
        );
        if (childSecret || projected != null) {
          result[key] = projected;
        }
      }
      return result.isEmpty ? null : result;
    }
    if (value is List) {
      if (!insideSecret) {
        final projectedItems = <Object?>[];
        var hasSecretChild = false;
        for (final item in value) {
          final projected = _extractSecretProjection(item, insideSecret: false);
          if (projected != null) {
            hasSecretChild = true;
          }
          projectedItems.add(projected);
        }
        return hasSecretChild ? projectedItems : null;
      }
      return value;
    }
    return insideSecret ? value : null;
  }
}
