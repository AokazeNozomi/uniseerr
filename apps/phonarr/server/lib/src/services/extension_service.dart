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
  static const int _maxManifestBytes = 1024 * 1024;
  static const String _manifestEntryPath = 'Payload/source.json';

  static final RegExp _sha256HexPattern = RegExp(r'^[0-9a-f]{64}$');
  static final RegExp _safeIdPattern = RegExp(r'^[A-Za-z0-9._-]{1,80}$');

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

  /// Registers all existing non-empty secret-like per-extension setting values
  /// with the injected [SecretRedactor].
  void registerStoredSecrets() {
    for (final extension in database.extensions.listExtensions()) {
      _registerExtensionSecrets(extension);
    }
  }

  List<ExtensionRepository> listRepositories() =>
      database.extensions.listRepositories();

  /// Registers a new extension repository index URL (validated as public HTTP(S)).
  ExtensionRepository addRepository({
    required String name,
    required String indexUrl,
    String? id,
  }) {
    final trimmedName = name.trim();
    if (trimmedName.isEmpty || trimmedName.length > 120) {
      throw const ValidationError(
        'Repository name must be between 1 and 120 characters.',
      );
    }
    final validatedUri = validateStrictPublicHttpUrl(
      indexUrl,
      httpsOnly: httpsOnly,
    );
    if (validatedUri == null) {
      throw const ValidationError(
        'Repository indexUrl must be a valid public HTTPS URL.',
      );
    }
    final normalizedUrl = validatedUri.toString();
    final repoId =
        (id != null && id.trim().isNotEmpty ? id.trim() : null) ??
        sha256Hex(normalizedUrl).substring(0, 16);
    _validateIdentifier(repoId, 'repository id');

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
      name: trimmedName,
      indexUrl: normalizedUrl,
      enabled: true,
      createdAt: formatSqliteUtcTimestamp(DateTime.now()),
    );
    database.extensions.upsertRepository(repository);
    return repository;
  }

  Future<void> deleteRepository(String repoId) async {
    final existing = database.extensions.getRepository(repoId);
    if (existing == null) {
      throw NotFoundError('Extension repository "$repoId" was not found.');
    }
    final extensions = database.extensions
        .listExtensions()
        .where((extension) => extension.repoId == repoId)
        .toList(growable: false);
    for (final extension in extensions) {
      await _unstageExtensionArtifacts(extension);
      await _deleteArtifactFileQuietly(extension.artifactPath);
    }
    database.extensions.deleteRepository(repoId);
  }

  /// Fetches `index.json` for [repoId] and updates extension metadata through
  /// the TrustGate (new extensions start `pending_approval`; digest or policy
  /// changes transition approved extensions to `digest_changed` and purge stale
  /// staged/on-disk artifacts).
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

    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      throw const UpstreamError('Extension repository returned invalid JSON.');
    }
    final List<Object?> rawEntries;
    if (decoded is Map && decoded['extensions'] is List) {
      rawEntries = decoded['extensions'] as List<Object?>;
    } else if (decoded is List) {
      rawEntries = decoded;
    } else {
      throw const UpstreamError(
        'Extension repository index must contain an "extensions" array.',
      );
    }

    final updated = <InstalledExtension>[];
    for (final rawEntry in rawEntries) {
      if (rawEntry is! Map) {
        continue;
      }
      final entry = <String, Object?>{
        for (final item in rawEntry.entries)
          if (item.key is String) item.key as String: item.value,
      };
      final id = entry['id'];
      final name = entry['name'];
      final version = entry['version'];
      final downloadUrl = entry['downloadUrl'] ?? entry['download_url'];
      final sha = entry['sha256'];
      if (id is! String ||
          name is! String ||
          version is! String ||
          downloadUrl is! String ||
          sha is! String) {
        continue;
      }
      _validateIdentifier(id, 'extension id');
      final normalizedSha = sha.trim().toLowerCase();
      if (!_sha256HexPattern.hasMatch(normalizedSha)) {
        throw ValidationError(
          'Extension "$id" declares an invalid SHA-256 digest.',
        );
      }
      final resolvedDownloadUrl = _resolveAndValidateDownloadUrl(
        baseUri: validatedUri,
        rawDownloadUrl: downloadUrl,
        extensionId: id,
      );
      final allowedHosts = _validateAllowedHostsList(
        entry['allowedHosts'] ?? entry['allowed_hosts'],
        fieldLabel: 'Extension "$id" allowedHosts',
      );
      final rawProxyPolicy =
          entry['jpProxyPolicy'] ?? entry['jp_proxy_policy'] ?? 'never';
      final JpProxyPolicy jpProxyPolicy;
      if (rawProxyPolicy is! String) {
        throw ValidationError(
          'Extension "$id" declares an invalid jpProxyPolicy.',
        );
      }
      try {
        jpProxyPolicy = JpProxyPolicy.fromWireValue(rawProxyPolicy);
      } on FormatException catch (error) {
        throw ValidationError(
          'Extension "$id" declares an invalid jpProxyPolicy: ${error.message}',
        );
      }
      final contentRating = entry['contentRating'] is String
          ? entry['contentRating'] as String
          : (entry['content_rating'] is String
                ? entry['content_rating'] as String
                : 'unknown');
      final capabilities = _readStringList(entry['capabilities']);

      final prior = database.extensions.getExtension(id);
      final saved = database.extensions.upsertDiscoveredExtension(
        id: id,
        repoId: repoId,
        name: name.trim(),
        version: version.trim(),
        downloadUrl: resolvedDownloadUrl.toString(),
        sha256: normalizedSha,
        allowedHosts: allowedHosts,
        jpProxyPolicy: jpProxyPolicy,
        contentRating: contentRating,
        capabilities: capabilities,
      );
      if (prior != null &&
          (saved.status == ExtensionStatus.digestChanged ||
              (prior.artifactPath != null && saved.artifactPath == null))) {
        await _unstageExtensionArtifacts(prior);
        await _deleteArtifactFileQuietly(prior.artifactPath);
      }
      updated.add(saved);
    }

    database.extensions.markRepositorySynced(repoId);
    return updated;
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
  Future<InstalledExtension> installExtension(String extensionId) async {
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
    final bytes = response.bodyBytes;
    final actualSha = sha256.convert(bytes).toString().toLowerCase();
    if (!constantTimeEqualsString(actualSha, extension.sha256)) {
      throw ConflictError(
        'Downloaded extension "$extensionId" SHA-256 mismatch; refusing install.',
      );
    }
    _verifyPxManifestMatches(extension, bytes);

    await extensionsDirectory.create(recursive: true);
    final safeFileName = sanitizeFilename(
      '${extension.id}-${actualSha.substring(0, 12)}.px',
      fallback: 'extension.px',
    );
    final targetFile = File(
      resolvePathWithinRoot(extensionsDirectory, safeFileName),
    );
    await atomicWriteFile(targetFile, bytes, posixMode: privateFileMode);
    final previousArtifactPath = extension.artifactPath;
    database.extensions.setArtifactPath(extensionId, targetFile.path);
    if (previousArtifactPath != null &&
        previousArtifactPath.isNotEmpty &&
        path.normalize(previousArtifactPath) !=
            path.normalize(targetFile.path)) {
      await _deleteArtifactFileQuietly(previousArtifactPath);
    }
    return _requireExtension(extensionId);
  }

  /// Explicitly approves an installed extension after verifying
  /// [expectedSha256], the on-disk `.px` SHA-256 digest, and the embedded
  /// `Payload/source.json` manifest policy all match the database record.
  Future<InstalledExtension> approveExtension(
    String extensionId, {
    required String expectedSha256,
  }) async {
    final normalizedExpected = expectedSha256.trim().toLowerCase();
    if (!_sha256HexPattern.hasMatch(normalizedExpected)) {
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
    _verifyPxManifestMatches(extension, bytes);
    database.extensions.approveExtension(extensionId, actualSha);
    return _requireExtension(extensionId);
  }

  /// Disables an extension and removes any staged artifact from the runner.
  Future<InstalledExtension> disableExtension(String extensionId) async {
    final extension = _requireExtension(extensionId);
    database.extensions.setStatus(extensionId, ExtensionStatus.disabled);
    await _unstageExtensionArtifacts(extension);
    return _requireExtension(extensionId);
  }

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
  /// in `phonarr-runner`, returning the staged artifact ID.
  Future<String> ensureApprovedAndStage(String extensionId) async {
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
        ecosystem: 'phonarr-px',
        artifactId: extensionId,
        expectedSha256: approvedSha,
        base64Bytes: base64Encode(bytes),
      ),
    );
    _stagedIds[cacheKey] = staged.stagedId;
    return staged.stagedId;
  }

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
    for (final secretValue in collectSecretSettingValues(extension.settings)) {
      _secretRedactor.register(secretValue);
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

  void _verifyPxManifestMatches(
    InstalledExtension extension,
    Uint8List archiveBytes,
  ) {
    final manifestJson = _readPxManifestJson(archiveBytes);
    final manifestId = manifestJson['id'];
    if (manifestId is! String || manifestId.trim() != extension.id) {
      throw ConflictError(
        'Extension "${extension.id}" package source.json id does not match repository record.',
      );
    }
    final manifestHosts = _validateAllowedHostsList(
      manifestJson['allowedHosts'],
      fieldLabel: 'Package source.json allowedHosts',
    );
    final expectedHosts = canonicalizeAllowedHosts(extension.allowedHosts);
    if (!_sameStringList(manifestHosts, expectedHosts)) {
      throw ConflictError(
        'Extension "${extension.id}" package source.json allowedHosts do not match repository record.',
      );
    }
    final rawProxyPolicy = manifestJson['jpProxyPolicy'];
    final JpProxyPolicy manifestProxyPolicy;
    if (rawProxyPolicy == null) {
      manifestProxyPolicy = JpProxyPolicy.never;
    } else if (rawProxyPolicy is String) {
      try {
        manifestProxyPolicy = JpProxyPolicy.fromWireValue(rawProxyPolicy);
      } on FormatException catch (error) {
        throw ValidationError(
          'Package source.json has invalid jpProxyPolicy: ${error.message}',
        );
      }
    } else {
      throw const ValidationError(
        'Package source.json field "jpProxyPolicy" must be a string.',
      );
    }
    if (manifestProxyPolicy != extension.jpProxyPolicy) {
      throw ConflictError(
        'Extension "${extension.id}" package source.json jpProxyPolicy does not match repository record.',
      );
    }
  }

  Map<String, Object?> _readPxManifestJson(Uint8List archiveBytes) {
    if (archiveBytes.isEmpty) {
      throw const ValidationError('Extension package is empty.');
    }
    if (archiveBytes.length > maxPxUncompressedBytes) {
      throw ValidationError(
        'Extension package exceeds maximum size of $maxPxUncompressedBytes bytes.',
      );
    }
    final entries = extractZipEntriesBounded(
      archiveBytes,
      maxEntries: maxPxEntries,
      maxUncompressedBytes: maxPxUncompressedBytes,
      label: '.px',
    );
    final manifestBytes = entries[_manifestEntryPath];
    if (manifestBytes == null) {
      throw const ValidationError(
        'Extension package is missing required Payload/source.json.',
      );
    }
    if (manifestBytes.length > _maxManifestBytes) {
      throw ValidationError(
        'Entry "$_manifestEntryPath" exceeds maximum allowed size of '
        '$_maxManifestBytes bytes.',
      );
    }
    final String manifestText;
    try {
      manifestText = utf8.decode(manifestBytes);
    } on FormatException {
      throw const ValidationError(
        'Entry "Payload/source.json" must be valid UTF-8 text.',
      );
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(manifestText);
    } on FormatException {
      throw const ValidationError(
        'Entry "Payload/source.json" is not valid JSON.',
      );
    }
    if (decoded is! Map) {
      throw const ValidationError(
        'Entry "Payload/source.json" must be a JSON object.',
      );
    }
    final result = <String, Object?>{};
    for (final item in decoded.entries) {
      if (item.key is! String) {
        throw const ValidationError(
          'Entry "Payload/source.json" must contain only string keys.',
        );
      }
      result[item.key as String] = item.value;
    }
    return result;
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

  static List<String> _validateAllowedHostsList(
    Object? raw, {
    required String fieldLabel,
  }) {
    if (raw is! List || raw.isEmpty) {
      throw ValidationError('$fieldLabel must be a non-empty list of strings.');
    }
    final entries = <String>[];
    for (final item in raw) {
      if (item is! String) {
        throw ValidationError('$fieldLabel must contain only strings.');
      }
      entries.add(item);
    }
    return canonicalizeAllowedHosts(normalizeAllowedHosts(entries));
  }

  static bool _sameStringList(List<String> left, List<String> right) {
    if (left.length != right.length) {
      return false;
    }
    for (var index = 0; index < left.length; index++) {
      if (left[index] != right[index]) {
        return false;
      }
    }
    return true;
  }

  static void _validateIdentifier(String value, String label) {
    if (!_safeIdPattern.hasMatch(value)) {
      throw ValidationError('Invalid $label "$value".');
    }
  }

  static List<String> _readStringList(Object? raw) {
    if (raw is! List) {
      return const <String>[];
    }
    return raw.whereType<String>().toList(growable: false);
  }
}
