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
import '../domain/inkarr_models.dart';
import '../storage/inkarr_database.dart';

/// Manages multi-ecosystem (`aidoku`, `paperback`, `mangayomi`, `tachi`)
/// extension repositories, artifact downloads, the SQLite SHA-256 TrustGate,
/// runner staging, and non-secret application settings.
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
  }) : _publicHttpClient =
           publicHttpClient ??
           PublicHttpClient(
             httpsOnly: httpsOnly,
             maxResponseBytes: maxArtifactBytes,
             maxRedirects: 5,
           ),
       _ownsHttpClient = publicHttpClient == null,
       _secretRedactor = secretRedactor ?? SecretRedactor() {
    registerStoredSecrets();
  }

  static const int defaultMaxArtifactBytes = 32 * 1024 * 1024;
  static const int maxRepositoryNameLength = 120;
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
  static final RegExp _sha256HexPattern = RegExp(r'^[0-9a-f]{64}$');
  // Longest ecosystem prefix ('paperback_'/'mangayomi_') is 10 chars and
  // deriveStagedArtifactId reserves 13 chars ('_' + 12-hex digest) inside 128.
  static final RegExp _safeIdPattern = RegExp(
    r'^[A-Za-z0-9][A-Za-z0-9._-]{0,104}$',
  );

  final InkarrDatabase database;
  final Directory extensionsDirectory;
  final RunnerRpcClient runnerClient;
  final http.Client _publicHttpClient;
  final bool _ownsHttpClient;
  final SecretRedactor _secretRedactor;
  final bool httpsOnly;
  final int maxArtifactBytes;
  final DateTime Function()? clock;

  /// Cached mapping from `extensionId@sha256` to staged runner artifact ID.
  final Map<String, String> _stagedIds = <String, String>{};
  final Map<String, Future<void>> _mutationTails = <String, Future<void>>{};

  DateTime _now() => (clock ?? DateTime.now)();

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

  /// Registers a new multi-ecosystem extension repository index URL (validated
  /// strictly as a public HTTP(S) URL). When [name] is omitted or blank, a
  /// clean URL-derived fallback name is stored.
  ExtensionRepository addRepository({
    String? name,
    required ExtensionEcosystem ecosystem,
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
    final repoId =
        (id != null && id.trim().isNotEmpty ? id.trim() : null) ??
        sha256Hex('${ecosystem.wireValue}|$validatedUri').substring(0, 16);
    _validateIdentifier(repoId, 'repository id');

    final existingByUrl = database.extensions
        .listRepositories()
        .where((repo) => repo.indexUrl == validatedUri.toString())
        .firstOrNull;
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
      createdAt: formatSqliteUtcTimestamp(_now()),
    );
    database.extensions.upsertRepository(repository);
    return repository;
  }

  Future<void> deleteRepository(String repoId) async {
    final existing = database.extensions.getRepository(repoId);
    if (existing == null) {
      throw NotFoundError('Extension repository "$repoId" was not found.');
    }
    final deletedExtensions = database.extensions.deleteRepository(repoId);
    for (final extension in deletedExtensions) {
      await _runSerialized(extension.id, () async {
        await _unstageExtensionArtifacts(extension);
        await _deleteArtifactFileQuietly(extension.artifactPath);
      });
    }
  }

  /// Syncs repository catalog metadata through `runnerClient.fetchCatalog` and
  /// enforces TrustGate transitions (`pending_approval` for new entries;
  /// `digest_changed` + artifact purge when digest, download URL, ecosystem, or
  /// API family changes).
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
          !_sha256HexPattern.hasMatch(normalizedSha)) {
        throw ValidationError(
          'Extension "${entry.id}" declares an invalid SHA-256 digest.',
        );
      }
      final resolvedDownloadUrl = _resolveAndValidateDownloadUrl(
        baseUri: validatedUri,
        rawDownloadUrl: entry.downloadUrl,
        extensionId: entry.id,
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
    final updated = <InstalledExtension>[];
    for (final (:prior, :saved) in batchResults) {
      if (prior != null &&
          (saved.status == ExtensionStatus.digestChanged ||
              (prior.artifactPath != null && saved.artifactPath == null))) {
        await _runSerialized(prior.id, () async {
          final current = database.extensions.getExtension(prior.id);
          final sameApproved =
              current != null &&
              current.isApprovedAndMatched &&
              current.approvedSha256 == prior.approvedSha256;
          if (!sameApproved) {
            await _unstageExtensionArtifacts(prior);
          }
          final priorPath = prior.artifactPath;
          final pathStillActive =
              priorPath != null &&
              current?.artifactPath != null &&
              path.normalize(current!.artifactPath!) ==
                  path.normalize(priorPath);
          if (!pathStillActive) {
            await _deleteArtifactFileQuietly(priorPath);
          }
        });
      }
      updated.add(saved);
    }
    return updated;
  }

  List<InstalledExtension> listExtensions({ExtensionStatus? status}) {
    final extensions = database.extensions.listExtensions(status: status);
    for (final extension in extensions) {
      _registerExtensionSecrets(extension);
    }
    return extensions;
  }

  /// Downloads an extension artifact (`.aix`, `.zip`, `.js`, or `.apk`) via
  /// `PublicHttpClient`, verifies SHA-256 when declared by the repository, and
  /// writes it with `0600` permissions while keeping it unapproved until an
  /// administrator approves its exact SHA-256 digest.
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

    final response = await _publicHttpClient.get(validatedDownload);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw UpstreamError(
        'Failed to download extension "$extensionId" (HTTP ${response.statusCode}).',
      );
    }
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
    if (extension.sha256.isNotEmpty &&
        !constantTimeEqualsString(actualSha, extension.sha256)) {
      throw ConflictError(
        'Downloaded extension "$extensionId" SHA-256 mismatch; refusing install.',
      );
    }

    await extensionsDirectory.create(recursive: true);
    final safeFileName = sanitizeFilename(
      '${extension.id}-${actualSha.substring(0, 12)}'
      '${extension.ecosystem.artifactExtension}',
      fallback: 'extension${extension.ecosystem.artifactExtension}',
    );
    final targetFile = File(
      resolvePathWithinRoot(extensionsDirectory, safeFileName),
    );
    await atomicWriteFile(targetFile, bytes, posixMode: privateFileMode);
    final previousArtifactPath = extension.artifactPath;
    try {
      database.extensions.setInstalledArtifact(
        id: extensionId,
        artifactPath: targetFile.path,
        sha256: actualSha,
        expectedDownloadUrl: extension.downloadUrl,
        expectedVersion: extension.version,
        expectedSha256: extension.sha256,
        expectedPolicy: extension,
      );
    } catch (_) {
      if (previousArtifactPath == null ||
          path.normalize(previousArtifactPath) !=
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

  /// Explicitly approves an installed extension after constant-time verifying
  /// [expectedSha256] against both the database digest and on-disk bytes.
  Future<InstalledExtension> approveExtension(
    String extensionId, {
    required String expectedSha256,
  }) => _runSerialized(extensionId, () async {
    final normalizedExpected = expectedSha256.trim().toLowerCase();
    if (!_sha256HexPattern.hasMatch(normalizedExpected)) {
      throw const ValidationError(
        'expectedSha256 must be a 64-character hex SHA-256 digest.',
      );
    }
    final extension = _requireExtension(extensionId);
    if (extension.sha256.isEmpty) {
      throw ConflictError(
        'Extension "$extensionId" has no installed digest to approve.',
      );
    }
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
      throw ConflictError(
        'Extension "$extensionId" artifact digest changed on disk; cannot approve.',
      );
    }
    database.extensions.approveExtension(
      extensionId,
      actualSha,
      expectedArtifactPath: extension.artifactPath,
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

  InstalledExtension updateSettings(
    String extensionId,
    Map<String, Object?> rawUpdates,
  ) {
    final existing = _requireExtension(extensionId);
    final merged = mergeExtensionSettings(existing.settings, rawUpdates);
    for (final secretValue in collectSecretSettingValues(merged)) {
      _secretRedactor.register(secretValue);
    }
    database.extensions.updateSettings(extensionId, merged);
    return _requireExtension(extensionId);
  }

  /// Enforces the SHA-256 TrustGate and ensures the approved artifact is staged
  /// in `inkarr-runner`, returning the staged artifact ID.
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
      throw ForbiddenError(
        'Extension "$extensionId" artifact bytes no longer match approved SHA-256.',
      );
    }

    final cacheKey = '$extensionId@$approvedSha';
    final cachedStagedId = _stagedIds[cacheKey];
    if (cachedStagedId != null) {
      return cachedStagedId;
    }

    if (extension.ecosystem == ExtensionEcosystem.paperback ||
        extension.ecosystem == ExtensionEcosystem.mangayomi) {
      final repository = database.extensions.getRepository(extension.repoId);
      if (repository != null) {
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
    }

    final staged = await runnerClient.stageArtifact(
      StageArtifactRequest(
        ecosystem: extension.ecosystem.wireValue,
        artifactId: extensionId,
        expectedSha256: approvedSha,
        base64Bytes: base64Encode(bytes),
      ),
    );

    final latest = database.extensions.getExtension(extensionId);
    if (latest == null ||
        !latest.isApprovedAndMatched ||
        !constantTimeEqualsString(latest.approvedSha256!, approvedSha) ||
        !constantTimeEqualsString(latest.sha256, approvedSha)) {
      if (runnerClient.isConfigured) {
        try {
          await runnerClient.deleteArtifact(staged.stagedId);
        } on DomainError {
          // Best-effort cleanup when approval was revoked mid-stage.
        }
      }
      throw ForbiddenError(
        'Extension "$extensionId" approval changed while staging.',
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

  /// Executes [action] with a verified, staged artifact ID for [extensionId].
  ///
  /// If `inkarr-runner` returns [NotFoundError] (for example after a runner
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
    } on ForbiddenError catch (error) {
      if (error.code != 'trust_denied') {
        rethrow;
      }
      invalidateStagedExtension(extensionId);
      final restagedId = await ensureApprovedAndStage(extensionId);
      return action(restagedId);
    }
  }

  void close() {
    if (_ownsHttpClient) {
      _publicHttpClient.close();
    }
  }

  Future<T> _runSerialized<T>(
    String extensionId,
    Future<T> Function() action,
  ) async {
    final previous = _mutationTails[extensionId] ?? Future<void>.value();
    final current = Completer<void>();
    _mutationTails[extensionId] = current.future;
    try {
      await previous;
      return await action();
    } finally {
      current.complete();
      if (identical(_mutationTails[extensionId], current.future)) {
        final _ = _mutationTails.remove(extensionId);
      }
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
    for (final secretValue in collectSecretSettingValues(extension.settings)) {
      _secretRedactor.register(secretValue);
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
    final resolvedPath = resolvePathWithinRoot(
      canonicalRoot,
      relativeArtifactPath,
    );
    return File(resolvedPath);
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
    final file = await _resolveArtifactFileSafely(
      artifactPath,
      throwContext: extension.id,
    );
    return file!.readAsBytes();
  }

  Uri _resolveAndValidateDownloadUrl({
    required Uri baseUri,
    required String rawDownloadUrl,
    required String extensionId,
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

  Future<void> _unstageExtensionArtifacts(InstalledExtension extension) async {
    await _unstageQuietly(extension.id, extension.sha256);
    final approvedSha = extension.approvedSha256;
    if (approvedSha != null && approvedSha != extension.sha256) {
      await _unstageQuietly(extension.id, approvedSha);
    }
  }

  Future<void> _unstageQuietly(String extensionId, String sha256Hex) async {
    if (sha256Hex.isEmpty) {
      return;
    }
    final cacheKey = '$extensionId@$sha256Hex';
    final stagedId = _stagedIds.remove(cacheKey);
    if (stagedId != null && runnerClient.isConfigured) {
      try {
        await runnerClient.deleteArtifact(stagedId);
      } on DomainError {
        // Best-effort cleanup of stale runner artifact.
      }
    }
  }

  Future<void> _deleteArtifactFileQuietly(String? artifactPath) async {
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

  static Future<Directory> _canonicalizeRoot(Directory directory) async {
    if (await directory.exists()) {
      return Directory(await directory.resolveSymbolicLinks());
    }
    return directory.absolute;
  }

  static void _validateIdentifier(String value, String label) {
    if (!_safeIdPattern.hasMatch(value) || value.contains('..')) {
      throw ValidationError('Invalid $label "$value".');
    }
  }
}
