import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/runner_rpc_client.dart';
import '../storage/phonarr_database.dart';
import '../storage/phonarr_models.dart';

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
           publicHttpClient ?? PublicHttpClient(httpsOnly: httpsOnly),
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
  static final RegExp _windowsDrivePrefix = RegExp(r'^[A-Za-z]:');
  static final RegExp _whitespacePattern = RegExp(r'\s');
  static final RegExp _hostLabelPattern = RegExp(
    r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$',
  );

  final PhonarrDatabase database;
  final Directory extensionsDirectory;
  final RunnerRpcClient runnerClient;
  final http.Client _publicHttpClient;
  final bool _ownsHttpClient;
  final SecretRedactor _secretRedactor;
  final bool httpsOnly;

  /// Registers all existing non-empty secret-like per-extension setting values
  /// with the injected [SecretRedactor].
  void registerStoredSecrets() {
    for (final extension in database.extensions.listExtensions()) {
      _registerExtensionSecrets(extension);
    }
  }

  final int maxPxEntries;
  final int maxPxUncompressedBytes;

  /// Cached mapping from `extensionId@sha256` to staged runner artifact ID.
  final Map<String, String> _stagedIds = <String, String>{};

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
    final repoId =
        (id != null && id.trim().isNotEmpty ? id.trim() : null) ??
        sha256Hex(validatedUri.toString()).substring(0, 16);
    _validateIdentifier(repoId, 'repository id');

    final repository = ExtensionRepository(
      id: repoId,
      name: trimmedName,
      indexUrl: validatedUri.toString(),
      enabled: true,
      createdAt: DateTime.now().toUtc().toIso8601String(),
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

    final response = await _publicHttpClient.get(
      validatedUri,
      headers: const <String, String>{'accept': 'application/json'},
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
      final allowedHosts = _validateAndNormalizeAllowedHosts(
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

    final response = await _publicHttpClient.get(validatedDownload);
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
    final merged = Map<String, Object?>.from(existing.settings);
    for (final entry in rawUpdates.entries) {
      if (isSecretLikeSettingKey(entry.key) &&
          entry.value == redactedSettingSentinel) {
        continue;
      }
      merged[entry.key] = entry.value;
      if (isSecretLikeSettingKey(entry.key) && entry.value is String) {
        final secretValue = entry.value as String;
        if (secretValue.isNotEmpty) {
          _secretRedactor.register(secretValue);
        }
      }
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

  InstalledExtension _requireExtension(String extensionId) {
    final extension = database.extensions.getExtension(extensionId);
    if (extension == null) {
      throw NotFoundError('Extension "$extensionId" was not found.');
    }
    _registerExtensionSecrets(extension);
    return extension;
  }

  void _registerExtensionSecrets(InstalledExtension extension) {
    for (final entry in extension.settings.entries) {
      if (isSecretLikeSettingKey(entry.key) && entry.value is String) {
        final secretValue = entry.value as String;
        if (secretValue.isNotEmpty) {
          _secretRedactor.register(secretValue);
        }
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
    final canonicalRoot = await pathNormalizeRoot(extensionsDirectory);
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
    final manifestHosts = _validateAndNormalizeAllowedHosts(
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
    try {
      final directory = ZipDirectory();
      final seenPaths = <String>{};
      var entryCount = 0;
      var totalUncompressedBytes = 0;
      var hasManifest = false;

      for (final header in directory.headers(
        InputMemoryStream(archiveBytes),
        verify: true,
        files: false,
      )) {
        final rawName = header.filename;
        final unixMode = header.externalFileAttributes >> 16;
        final fileType = unixMode & 0xF000;
        if (fileType == 0xA000) {
          throw ForbiddenError(
            'Blocked symlink entry in .px archive: $rawName',
          );
        }
        if (unixMode != 0 &&
            fileType != 0 &&
            fileType != 0x8000 &&
            fileType != 0x4000) {
          throw ForbiddenError(
            'Blocked non-regular entry in .px archive: $rawName',
          );
        }

        entryCount += 1;
        if (entryCount > maxPxEntries) {
          throw ValidationError(
            'Extension package exceeds maximum entry count ($maxPxEntries).',
          );
        }

        final normalizedPath = _validateStrictArchiveEntryPath(
          rawName,
          allowTrailingSlash: true,
        );
        if (!seenPaths.add(normalizedPath.toLowerCase())) {
          throw ValidationError(
            'Duplicate entry path in .px archive: $normalizedPath',
          );
        }

        final isDirectory =
            rawName.endsWith('/') ||
            ((header.versionMadeBy >> 8) == 0 &&
                (header.externalFileAttributes & 0x10) != 0) ||
            (unixMode != 0 && fileType == 0x4000);
        if (isDirectory) {
          continue;
        }
        if (header.uncompressedSize < 0 ||
            header.uncompressedSize >
                maxPxUncompressedBytes - totalUncompressedBytes) {
          throw ValidationError(
            'Extension package exceeds maximum uncompressed size of $maxPxUncompressedBytes bytes.',
          );
        }
        totalUncompressedBytes += header.uncompressedSize;
        if (normalizedPath == _manifestEntryPath) {
          hasManifest = true;
        }
      }

      if (directory.filePosition < 0) {
        throw const ValidationError(
          'Extension package is not a valid ZIP archive.',
        );
      }
      if (!hasManifest) {
        throw const ValidationError(
          'Extension package is missing required Payload/source.json.',
        );
      }

      final archive = ZipDecoder().decodeStream(
        InputMemoryStream(archiveBytes),
        verify: true,
      );
      var remainingBytes = maxPxUncompressedBytes;
      String? manifestText;
      for (final entry in archive.files) {
        if (entry.isSymbolicLink ||
            entry.isHardLink ||
            (entry.mode & 0xF000) == 0xA000) {
          throw ForbiddenError(
            'Blocked link entry in .px archive: ${entry.name}',
          );
        }
        final normalizedPath = _validateStrictArchiveEntryPath(
          entry.name,
          allowTrailingSlash: true,
        );
        if (entry.isDirectory || entry.name.endsWith('/')) {
          continue;
        }
        final entryBudget = normalizedPath == _manifestEntryPath
            ? (remainingBytes < _maxManifestBytes
                  ? remainingBytes
                  : _maxManifestBytes)
            : remainingBytes;
        final output = _BoundedArchiveOutputStream(maxBytes: entryBudget);
        entry.writeContent(output);
        final entryBytes = output.takeBytes();
        remainingBytes -= entryBytes.length;
        if (normalizedPath == _manifestEntryPath) {
          try {
            manifestText = utf8.decode(entryBytes);
          } on FormatException {
            throw const ValidationError(
              'Entry "Payload/source.json" must be valid UTF-8 text.',
            );
          }
        }
      }

      if (manifestText == null) {
        throw const ValidationError(
          'Extension package is missing required Payload/source.json.',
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
    } on ArchiveException catch (error) {
      throw ValidationError('Invalid .px ZIP archive: ${error.message}');
    }
  }

  Uri _resolveAndValidateDownloadUrl({
    required Uri baseUri,
    required String rawDownloadUrl,
    required String extensionId,
  }) {
    if (rawDownloadUrl.isEmpty ||
        _containsControlCharacters(rawDownloadUrl) ||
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

  static Future<Directory> pathNormalizeRoot(Directory directory) async {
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
      final canonicalRoot = await pathNormalizeRoot(extensionsDirectory);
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

  static String _validateStrictArchiveEntryPath(
    String rawPath, {
    bool allowTrailingSlash = false,
  }) {
    if (rawPath.isEmpty || _containsControlCharacters(rawPath)) {
      throw ForbiddenError('Invalid relative path in .px archive: "$rawPath".');
    }
    if (rawPath.contains(r'\')) {
      throw ForbiddenError(
        'Backslashes are forbidden in .px archive path: "$rawPath".',
      );
    }
    if (rawPath.startsWith('/') || _windowsDrivePrefix.hasMatch(rawPath)) {
      throw ForbiddenError(
        'Absolute paths are forbidden in .px archive: "$rawPath".',
      );
    }
    var candidate = rawPath;
    if (allowTrailingSlash && candidate.endsWith('/')) {
      candidate = candidate.substring(0, candidate.length - 1);
      if (candidate.isEmpty) {
        throw ForbiddenError(
          'Invalid empty relative path in .px archive: "$rawPath".',
        );
      }
    }
    for (final segment in candidate.split('/')) {
      if (segment.isEmpty || segment == '.' || segment == '..') {
        throw ForbiddenError('Unsafe path segment in .px archive: "$rawPath".');
      }
    }
    return candidate;
  }

  static List<String> _validateAndNormalizeAllowedHosts(
    Object? raw, {
    required String fieldLabel,
  }) {
    if (raw is! List || raw.isEmpty) {
      throw ValidationError('$fieldLabel must be a non-empty list of strings.');
    }
    final normalized = <String>[];
    for (final item in raw) {
      if (item is! String) {
        throw ValidationError('$fieldLabel must contain only strings.');
      }
      var entry = item.trim().toLowerCase();
      if (entry.isEmpty ||
          _whitespacePattern.hasMatch(entry) ||
          _containsControlCharacters(entry) ||
          entry.contains('/') ||
          entry.contains(r'\') ||
          entry.contains('@') ||
          entry.contains(':')) {
        throw ValidationError('Invalid $fieldLabel entry: "$item".');
      }
      if (entry.endsWith('.')) {
        entry = entry.substring(0, entry.length - 1);
      }
      if (entry.isEmpty || entry == '*') {
        throw ValidationError('Bare wildcard "*" is forbidden in $fieldLabel.');
      }
      if (entry.startsWith('*.')) {
        final baseDomain = entry.substring(2);
        if (baseDomain.isEmpty ||
            baseDomain.contains('*') ||
            !_isValidDomainName(baseDomain) ||
            parseIpAddress(baseDomain) != null) {
          throw ValidationError(
            'Invalid wildcard host in $fieldLabel: "$item".',
          );
        }
        normalized.add('*.$baseDomain');
        continue;
      }
      if (entry.contains('*')) {
        throw ValidationError('Invalid wildcard host in $fieldLabel: "$item".');
      }
      final ipAddress = parseIpAddress(entry);
      if (ipAddress != null) {
        if (!isPublicIpAddress(ipAddress)) {
          throw ValidationError(
            'Non-public IP literal is forbidden in $fieldLabel: "$item".',
          );
        }
        normalized.add(ipAddress.address.toLowerCase());
      } else if (_isValidDomainName(entry)) {
        normalized.add(entry);
      } else {
        throw ValidationError('Invalid host entry in $fieldLabel: "$item".');
      }
    }
    return canonicalizeAllowedHosts(normalized);
  }

  static bool _isValidDomainName(String domain) {
    if (domain.length > 253 ||
        domain.startsWith('.') ||
        domain.endsWith('.') ||
        domain.contains('..')) {
      return false;
    }
    final labels = domain.split('.');
    if (labels.length < 2) {
      return false;
    }
    return labels.every(_hostLabelPattern.hasMatch);
  }

  static bool _containsControlCharacters(String value) {
    for (var index = 0; index < value.length; index++) {
      final codeUnit = value.codeUnitAt(index);
      if (codeUnit < 0x20 || codeUnit == 0x7F) {
        return true;
      }
    }
    return false;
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

final class _BoundedArchiveOutputStream extends OutputStream {
  _BoundedArchiveOutputStream({required this.maxBytes})
    : super(byteOrder: ByteOrder.littleEndian);

  final int maxBytes;
  final BytesBuilder _buffer = BytesBuilder(copy: false);
  int _bytesWritten = 0;

  void _reserve(int count) {
    if (count < 0 || count > maxBytes - _bytesWritten) {
      throw const ValidationError(
        'Extension package decompressed content exceeds allowed byte quota.',
      );
    }
    _bytesWritten += count;
  }

  Uint8List takeBytes() => _buffer.takeBytes();

  @override
  int get length => _bytesWritten;

  @override
  void clear() {
    _buffer.clear();
    _bytesWritten = 0;
  }

  @override
  void flush() {}

  @override
  void writeByte(int value) {
    _reserve(1);
    _buffer.addByte(value);
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    final count = length ?? bytes.length;
    _reserve(count);
    if (count == bytes.length) {
      _buffer.add(bytes);
    } else {
      _buffer.add(bytes.sublist(0, count));
    }
  }

  @override
  void writeRange(Uint8List bytes, int start, int end) {
    final count = end - start;
    _reserve(count);
    _buffer.add(Uint8List.sublistView(bytes, start, end));
  }

  @override
  void writeStream(InputStream stream) {
    _reserve(stream.length);
    _buffer.add(stream.toUint8List());
  }

  @override
  Uint8List subset(int start, [int? end]) {
    final snapshot = _buffer.toBytes();
    return Uint8List.sublistView(snapshot, start, end);
  }
}
