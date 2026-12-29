import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/runner_rpc_client.dart';
import '../domain/phonarr_models.dart';
import '../storage/phonarr_database.dart';
import 'extension_repository_manifest.dart';

/// Manages external `.px` extension repositories, artifact downloads, the
/// SQLite SHA-256 TrustGate, and staging into `phonarr-runner`.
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
  }) : _publicHttpClient =
           publicHttpClient ??
           PublicHttpClient(
             httpsOnly: httpsOnly,
             maxResponseBytes: maxPxUncompressedBytes,
           ),
       _ownsHttpClient = publicHttpClient == null,
       _secretRedactor = secretRedactor ?? SecretRedactor() {
    registerStoredSecrets();
  }

  static const int defaultMaxPxEntries = 64;
  static const int defaultMaxPxUncompressedBytes = 10 * 1024 * 1024;
  static const int maxSettingsNestingDepth = 16;
  static const String runnerEcosystem = 'phonarr-px';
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

  final PhonarrDatabase database;
  final Directory extensionsDirectory;
  final RunnerRpcClient runnerClient;
  final http.Client _publicHttpClient;
  final bool _ownsHttpClient;
  final SecretRedactor _secretRedactor;
  final bool httpsOnly;
  final int maxPxEntries;
  final int maxPxUncompressedBytes;

  /// Cached mapping from `extensionId@sha256` to staged runner artifact ID.
  final Map<String, String> _stagedIds = <String, String>{};
  final Map<String, Future<void>> _extensionMutationTails =
      <String, Future<void>>{};

  /// Registers all existing non-empty secret-like per-extension setting values
  /// with the injected [SecretRedactor].
  void registerStoredSecrets() {
    for (final extension in database.extensions.listExtensions()) {
      _registerExtensionSecrets(extension);
    }
  }

  List<ExtensionRepository> listRepositories() =>
      database.extensions.listRepositories();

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

  /// Returns a single-line, redacted error summary suitable for API responses
  /// without leaking secrets or stack traces.
  String formatSafeSyncError(Object error) {
    final raw = error is DomainError ? error.message : error.toString();
    final redacted = _secretRedactor
        .redactString(raw)
        .replaceAll(RegExp(r'[\x00-\x1F\x7F]+'), ' ')
        .trim();
    if (redacted.isEmpty) {
      return 'Failed to sync repository.';
    }
    return redacted.length > 240 ? redacted.substring(0, 240) : redacted;
  }

  /// Registers a new extension repository index URL (validated as public HTTP(S)).
  /// When [name] is omitted or blank, a clean URL-derived fallback name is stored.
  ExtensionRepository addRepository({
    String? name,
    required String indexUrl,
    String? id,
  }) {
    final validatedUri = validateStrictPublicHttpUrl(
      indexUrl,
      httpsOnly: httpsOnly,
    );
    if (validatedUri == null) {
      throw const ValidationError(
        'Repository indexUrl must be a valid public HTTPS URL.',
      );
    }
    final explicitName = name?.trim() ?? '';
    final String resolvedName;
    if (explicitName.isEmpty) {
      resolvedName = deriveRepositoryNameFromUrl(validatedUri);
    } else {
      if (explicitName.length > maxRepositoryNameLength ||
          containsControlCharacters(explicitName)) {
        throw const ValidationError(
          'Repository name must be between 1 and 120 characters without control characters.',
        );
      }
      resolvedName = explicitName;
    }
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
      createdAt: formatSqliteUtcTimestamp(DateTime.now()),
    );
    database.extensions.upsertRepository(repository);
    return repository;
  }

  Future<void> deleteRepository(String repoId) async {
    final deletedExtensions = database.extensions.deleteRepository(repoId);
    final removedSecrets = <String>{
      for (final extension in deletedExtensions)
        ...collectSecretSettingValues(
          extension.settings,
          maxDepth: maxSettingsNestingDepth,
        ),
    };
    _unregisterSupersededSecrets(removedSecrets);
    for (final extension in deletedExtensions) {
      await _runSerialized(extension.id, () async {
        await _unstageExtensionArtifacts(extension);
        final artifactPath = extension.artifactPath;
        if (artifactPath != null && artifactPath.isNotEmpty) {
          final current = database.extensions.getExtension(extension.id);
          if (current == null ||
              current.artifactPath == null ||
              path.normalize(current.artifactPath!) !=
                  path.normalize(artifactPath)) {
            await _deleteArtifactFileQuietly(artifactPath);
          }
        }
      });
    }
  }

  /// Fetches `index.json` for [repoId], validates every entry up front,
  /// commits all entries and `last_synced_at` in one transaction, and cleans up
  /// stale runner/on-disk artifacts only after commit.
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

    final response = await _httpGet(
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

    for (final change in changes) {
      final prior = change.prior;
      if (prior != null &&
          (change.saved.status == ExtensionStatus.digestChanged ||
              (prior.artifactPath != null &&
                  change.saved.artifactPath == null))) {
        await _runSerialized(prior.id, () async {
          await _unstageExtensionArtifacts(prior);
          final priorArtifactPath = prior.artifactPath;
          if (priorArtifactPath != null && priorArtifactPath.isNotEmpty) {
            final current = database.extensions.getExtension(prior.id);
            if (current == null ||
                current.artifactPath == null ||
                path.normalize(current.artifactPath!) !=
                    path.normalize(priorArtifactPath)) {
              await _deleteArtifactFileQuietly(priorArtifactPath);
            }
          }
        });
      }
    }

    return changes.map((change) => change.saved).toList(growable: false);
  }

  List<InstalledExtension> listExtensions({ExtensionStatus? status}) {
    final extensions = database.extensions.listExtensions(status: status);
    for (final extension in extensions) {
      _registerExtensionSecrets(extension);
    }
    return extensions;
  }

  /// Downloads and verifies the `.px` artifact (both SHA-256 and embedded
  /// `Payload/source.json` policy fields) into `<CONFIG_DIR>/extensions/`,
  /// keeping it unapproved until explicit admin approval.
  Future<InstalledExtension> installExtension(
    String extensionId,
  ) => _runSerialized(extensionId, () async {
    final extension = _requireExtension(extensionId);
    final validatedDownload = validateStrictPublicHttpUrl(
      extension.downloadUrl,
      httpsOnly: httpsOnly,
    );
    if (validatedDownload == null) {
      throw const ForbiddenError(
        'Extension downloadUrl failed outbound URL policy.',
      );
    }

    final response = await _httpGet(
      validatedDownload,
      operation: 'download extension "$extensionId"',
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw UpstreamError(
        'Failed to download extension "$extensionId" (HTTP ${response.statusCode}).',
      );
    }
    final latestBeforeWrite = _requireExtension(extensionId);
    final bytes = response.bodyBytes;
    final actualSha = sha256.convert(bytes).toString().toLowerCase();
    if (!constantTimeEqualsString(actualSha, latestBeforeWrite.sha256)) {
      throw ConflictError(
        'Downloaded extension "$extensionId" SHA-256 mismatch; refusing install.',
      );
    }
    verifyPxManifestMatches(
      latestBeforeWrite,
      bytes,
      maxPxEntries: maxPxEntries,
      maxPxUncompressedBytes: maxPxUncompressedBytes,
    );

    await extensionsDirectory.create(recursive: true);
    final safeFileName = sanitizeFilename(
      '${latestBeforeWrite.id}-${actualSha.substring(0, 12)}.px',
      fallback: 'extension.px',
    );
    final targetFile = File(
      resolvePathWithinRoot(extensionsDirectory, safeFileName),
    );
    await atomicWriteFile(targetFile, bytes, posixMode: privateFileMode);
    final String? previousArtifactPath;
    try {
      previousArtifactPath = database.extensions.setArtifactPathIfDigestMatches(
        extensionId,
        expectedSha256: actualSha,
        artifactPath: targetFile.path,
        expectedPolicy: latestBeforeWrite,
      );
    } on DomainError {
      final currentAfterConflict = database.extensions.getExtension(
        extensionId,
      );
      if (currentAfterConflict?.artifactPath == null ||
          path.normalize(currentAfterConflict!.artifactPath!) !=
              path.normalize(targetFile.path)) {
        await _deleteArtifactFileQuietly(targetFile.path);
      }
      rethrow;
    }
    if (previousArtifactPath != null &&
        previousArtifactPath.isNotEmpty &&
        path.normalize(previousArtifactPath) !=
            path.normalize(targetFile.path)) {
      await _deleteArtifactFileQuietly(previousArtifactPath);
    }
    return _requireExtension(extensionId);
  });

  /// Explicitly approves an installed extension after verifying
  /// [expectedSha256], the on-disk `.px` SHA-256 digest, and the embedded
  /// `Payload/source.json` manifest policy all match the database record.
  Future<InstalledExtension> approveExtension(
    String extensionId, {
    required String expectedSha256,
  }) => _runSerialized(extensionId, () async {
    final normalizedExpected = expectedSha256.trim().toLowerCase();
    if (!sha256HexPattern.hasMatch(normalizedExpected)) {
      throw const ValidationError(
        'expectedSha256 must be a 64-character hex SHA-256 digest.',
      );
    }
    final extension = _requireExtension(extensionId);
    if (!constantTimeEqualsString(normalizedExpected, extension.sha256)) {
      throw ConflictError(
        'Extension "$extensionId" expectedSha256 does not match the current manifest digest.',
      );
    }
    final bytes = await _readVerifiedArtifactBytes(extension);
    final actualSha = sha256.convert(bytes).toString().toLowerCase();
    if (!constantTimeEqualsString(actualSha, extension.sha256) ||
        !constantTimeEqualsString(actualSha, normalizedExpected)) {
      database.extensions.setStatus(extensionId, ExtensionStatus.digestChanged);
      database.extensions.clearArtifactPath(extensionId);
      await _deleteArtifactFileQuietly(extension.artifactPath);
      throw ConflictError(
        'Extension "$extensionId" artifact digest changed on disk; cannot approve.',
      );
    }
    verifyPxManifestMatches(
      extension,
      bytes,
      maxPxEntries: maxPxEntries,
      maxPxUncompressedBytes: maxPxUncompressedBytes,
    );
    database.extensions.approveExtension(
      extensionId,
      actualSha,
      expectedPolicy: extension,
    );
    return _requireExtension(extensionId);
  });

  /// Disables an extension and removes any staged artifact from the runner.
  Future<InstalledExtension> disableExtension(String extensionId) =>
      _runSerialized(extensionId, () async {
        final extension = _requireExtension(extensionId);
        database.extensions.setStatus(extensionId, ExtensionStatus.disabled);
        await _unstageExtensionArtifacts(extension);
        return _requireExtension(extensionId);
      });

  /// Merges [rawUpdates] into [extensionId]'s settings, enforces nesting depth,
  /// rotates redactor registrations, and unstages/resets runner cookies when
  /// any secret-like setting value changes.
  Future<InstalledExtension> updateSettings(
    String extensionId,
    Map<String, Object?> rawUpdates,
  ) => _runSerialized(extensionId, () async {
    _assertSettingsNestingDepth(rawUpdates, 0);
    final existing = _requireExtension(extensionId);
    final previousSecrets = collectSecretSettingValues(
      existing.settings,
      maxDepth: maxSettingsNestingDepth,
    ).toSet();
    final merged = mergeExtensionSettings(
      existing.settings,
      rawUpdates,
      maxDepth: maxSettingsNestingDepth,
    );
    _assertSettingsNestingDepth(merged, 0);
    final secretChanged = _didSecretSettingChange(existing.settings, merged);
    database.extensions.updateSettings(extensionId, merged);
    for (final secretValue in collectSecretSettingValues(
      merged,
      maxDepth: maxSettingsNestingDepth,
    )) {
      _secretRedactor.register(secretValue);
    }
    _unregisterSupersededSecrets(previousSecrets);
    if (secretChanged) {
      await _unstageExtensionArtifacts(existing);
    }
    return _requireExtension(extensionId);
  });

  /// Enforces the SHA-256 TrustGate and ensures the approved artifact is staged
  /// in `phonarr-runner`, returning the staged artifact ID.
  Future<String> ensureApprovedAndStage(
    String extensionId,
  ) => _runSerialized(extensionId, () async {
    final extension = _requireExtension(extensionId);
    if (extension.status == ExtensionStatus.pendingApproval) {
      throw ForbiddenError(
        'Extension "$extensionId" is pending administrator approval.',
      );
    }
    if (extension.status == ExtensionStatus.digestChanged) {
      throw ForbiddenError(
        'Extension "$extensionId" digest changed and requires re-approval.',
      );
    }
    if (extension.status == ExtensionStatus.disabled) {
      throw ForbiddenError('Extension "$extensionId" is disabled.');
    }
    final approvedSha = extension.approvedSha256;
    if (approvedSha == null ||
        approvedSha.isEmpty ||
        !constantTimeEqualsString(approvedSha, extension.sha256)) {
      database.extensions.setStatus(extensionId, ExtensionStatus.digestChanged);
      throw ForbiddenError(
        'Extension "$extensionId" approved digest does not match manifest.',
      );
    }

    final bytes = await _readVerifiedArtifactBytes(extension);
    final actualSha = sha256.convert(bytes).toString().toLowerCase();
    if (!constantTimeEqualsString(actualSha, approvedSha)) {
      database.extensions.setStatus(extensionId, ExtensionStatus.digestChanged);
      database.extensions.clearArtifactPath(extensionId);
      await _unstageQuietly(extensionId, approvedSha);
      await _deleteArtifactFileQuietly(extension.artifactPath);
      throw ForbiddenError(
        'Extension "$extensionId" artifact bytes no longer match approved SHA-256.',
      );
    }

    final cacheKey = '$extensionId@$approvedSha';
    final cachedStagedId = _stagedIds[cacheKey];
    if (cachedStagedId != null) {
      return cachedStagedId;
    }

    final staged = await runnerClient.stageArtifact(
      StageArtifactRequest(
        ecosystem: runnerEcosystem,
        artifactId: extensionId,
        expectedSha256: approvedSha,
        base64Bytes: base64Encode(bytes),
      ),
    );

    final current = database.extensions.getExtension(extensionId);
    final stillApproved =
        current != null &&
        current.status == ExtensionStatus.approved &&
        current.approvedSha256 != null &&
        constantTimeEqualsString(current.approvedSha256!, approvedSha) &&
        constantTimeEqualsString(current.sha256, approvedSha);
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

  /// Runs [action] with a verified, staged artifact ID for [extensionId].
  ///
  /// If `phonarr-runner` returns [NotFoundError] (for example after a runner
  /// restart drops in-memory staged artifacts), invalidates the cached staged
  /// ID, re-verifies and re-stages the artifact once, and retries [action] once.
  Future<T> withStagedExtension<T>(
    String extensionId,
    Future<T> Function(String stagedId) action,
  ) async {
    final stagedId = await ensureApprovedAndStage(extensionId);
    try {
      return await action(stagedId);
    } on NotFoundError {
      invalidateStagedExtension(extensionId);
      final restagedId = await ensureApprovedAndStage(extensionId);
      return action(restagedId);
    }
  }

  /// Releases the HTTP client if owned by this service.
  void close() {
    if (_ownsHttpClient) {
      _publicHttpClient.close();
    }
  }

  Future<T> _runSerialized<T>(String extensionId, Future<T> Function() action) {
    final previous =
        _extensionMutationTails[extensionId] ?? Future<void>.value();
    final completer = Completer<T>();
    final done = Completer<void>();
    _extensionMutationTails[extensionId] = done.future;

    unawaited(() async {
      await previous;
      try {
        completer.complete(await action());
      } on Object catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      } finally {
        if (identical(_extensionMutationTails[extensionId], done.future)) {
          unawaited(_extensionMutationTails.remove(extensionId));
        }
        done.complete();
      }
    }());

    return completer.future;
  }

  Future<http.Response> _httpGet(
    Uri uri, {
    Map<String, String>? headers,
    required String operation,
  }) async {
    try {
      return await _publicHttpClient.get(uri, headers: headers);
    } on DomainError {
      rethrow;
    } on Object catch (error) {
      throw UpstreamError(
        'Failed to $operation: ${_secretRedactor.redactString(error.toString())}',
      );
    }
  }

  InstalledExtension _requireExtension(String extensionId) {
    final extension = database.extensions.getExtension(extensionId);
    if (extension == null) {
      throw NotFoundError('Extension "$extensionId" was not found.');
    }
    _registerExtensionSecrets(extension);
    return extension;
  }

  void _registerExtensionSecrets(InstalledExtension extension) {
    for (final secretValue in collectSecretSettingValues(
      extension.settings,
      maxDepth: maxSettingsNestingDepth,
    )) {
      _secretRedactor.register(secretValue);
    }
  }

  void _unregisterSupersededSecrets(Set<String> candidateSecrets) {
    if (candidateSecrets.isEmpty) {
      return;
    }
    final activeSecrets = <String>{
      for (final extension in database.extensions.listExtensions())
        ...collectSecretSettingValues(
          extension.settings,
          maxDepth: maxSettingsNestingDepth,
        ),
    };
    for (final secret in candidateSecrets) {
      if (!activeSecrets.contains(secret)) {
        _secretRedactor.unregister(secret);
      }
    }
  }

  Future<Uint8List> _readVerifiedArtifactBytes(
    InstalledExtension extension,
  ) async {
    final artifactPath = extension.artifactPath;
    if (artifactPath == null || artifactPath.isEmpty) {
      throw ConflictError(
        'Extension "${extension.id}" artifact is not installed yet.',
      );
    }
    final entityType = await FileSystemEntity.type(
      artifactPath,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.link) {
      throw ConflictError(
        'Extension "${extension.id}" artifact path must not be a symlink.',
      );
    }
    final artifactFile = File(artifactPath);
    if (entityType != FileSystemEntityType.file ||
        !await artifactFile.exists()) {
      throw ConflictError(
        'Extension "${extension.id}" artifact file is missing on disk.',
      );
    }
    final canonicalRoot = await _pathNormalizeRoot(extensionsDirectory);
    final canonicalArtifactPath = path.normalize(
      await artifactFile.resolveSymbolicLinks(),
    );
    final relativeArtifactPath = path.relative(
      canonicalArtifactPath,
      from: path.normalize(canonicalRoot.path),
    );
    final resolvedPath = resolvePathWithinRoot(
      canonicalRoot,
      relativeArtifactPath,
    );
    return File(resolvedPath).readAsBytes();
  }

  static Future<Directory> _pathNormalizeRoot(Directory directory) async {
    if (await directory.exists()) {
      return Directory(await directory.resolveSymbolicLinks());
    }
    return directory.absolute;
  }

  Future<void> _unstageExtensionArtifacts(InstalledExtension extension) async {
    await _unstageQuietly(extension.id, extension.sha256);
    final approvedSha = extension.approvedSha256;
    if (approvedSha != null && approvedSha != extension.sha256) {
      await _unstageQuietly(extension.id, approvedSha);
    }
  }

  Future<void> _unstageQuietly(String extensionId, String sha256Hex) async {
    final cacheKey = '$extensionId@$sha256Hex';
    final cachedStagedId = _stagedIds.remove(cacheKey);
    String? stagedId = cachedStagedId;
    if (stagedId == null &&
        sha256HexPattern.hasMatch(sha256Hex.toLowerCase())) {
      try {
        stagedId = deriveStagedArtifactId(
          runnerEcosystem,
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

  Future<void> _deleteStagedArtifactBestEffort(String stagedId) async {
    if (!runnerClient.isConfigured) {
      return;
    }
    try {
      await runnerClient.deleteArtifact(stagedId);
    } on DomainError {
      // Best-effort cleanup of stale runner artifact.
    }
  }

  Future<void> _deleteArtifactFileQuietly(String? artifactPath) async {
    if (artifactPath == null || artifactPath.isEmpty) {
      return;
    }
    try {
      final entityType = await FileSystemEntity.type(
        artifactPath,
        followLinks: false,
      );
      if (entityType != FileSystemEntityType.file) {
        return;
      }
      final canonicalRoot = await _pathNormalizeRoot(extensionsDirectory);
      final file = File(artifactPath);
      final canonicalArtifactPath = path.normalize(
        await file.resolveSymbolicLinks(),
      );
      final relativePath = path.relative(
        canonicalArtifactPath,
        from: path.normalize(canonicalRoot.path),
      );
      final resolved = resolvePathWithinRoot(canonicalRoot, relativePath);
      await File(resolved).delete();
    } on DomainError {
      // Refuse to delete anything outside extensionsDirectory.
    } on FileSystemException {
      // Best-effort cleanup of stale artifact file.
    }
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
