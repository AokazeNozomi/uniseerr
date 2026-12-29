import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:uniseerr_providers/uniseerr_providers.dart';

import '../config/uniseerr_config.dart';
import '../storage/metadata_extension_repository.dart';
import '../storage/uniseerr_database.dart';

/// Cached read-only metadata extracted from bundled built-in scripts so
/// repeated app initializations in the same process stay fast.
final class _CachedBuiltinBundle {
  const _CachedBuiltinBundle({
    required this.id,
    required this.script,
    required this.sha256,
    required this.manifest,
  });

  final String id;
  final String script;
  final String sha256;
  final MetadataExtensionManifest manifest;
}

/// Resolved discoverable extension metadata bundled with its manifest.
@immutable
final class DiscoverableExtension {
  const DiscoverableExtension({required this.record, required this.manifest});

  final MetadataExtensionRecord record;
  final MetadataExtensionManifest manifest;
}

/// Manages UniSeerr's removable QuickJS metadata extensions, HTTPS repository
/// indexing, SHA-256 Trust Gate approval, redacted secret settings, and
/// isolated [MetadataExtensionHost] execution.
final class MetadataExtensionService {
  MetadataExtensionService({
    required this.database,
    required this.config,
    Directory? extensionsDirectory,
    this.builtinProvidersDir,
    ProviderPool? pool,
    http.Client? publicHttpClient,
    this._metadataHttpClient,
    this._proxyHttpClient,
    SecretRedactor? redactor,
    Logger? logger,
    DateTime Function()? clock,
    this.httpsOnly = true,
    this.maxRepoResponseBytes = defaultMaxRepoResponseBytes,
    this.maxRepoEntries = defaultMaxRepoEntries,
    this.maxScriptBytes = defaultMaxScriptBytes,
    this.onChanged,
  }) : extensionsDirectory =
           extensionsDirectory ??
           Directory(path.join(config.configDir, 'extensions')),
       _pool = pool ?? ProviderPool(),
       _ownsPool = pool == null,
       _publicHttpClient =
           publicHttpClient ??
           PublicHttpClient(
             httpsOnly: httpsOnly,
             maxRedirects: 3,
             maxResponseBytes: maxRepoResponseBytes,
             timeout: const Duration(seconds: 20),
           ),
       _ownsPublicHttpClient = publicHttpClient == null,
       redactor = redactor ?? SecretRedactor(),
       _logger = logger ?? Logger('uniseerr.metadata_extensions'),
       _clock = clock ?? DateTime.now {
    _registerAllStoredSecrets();
  }

  static const int defaultMaxRepoResponseBytes = 8 * 1024 * 1024;
  static const int defaultMaxRepoEntries = 5000;
  static const int defaultMaxScriptBytes = 2 * 1024 * 1024;
  static const int _minCookieSecretLength = 8;
  static const String redactedSettingPlaceholder = '[REDACTED]';

  static final RegExp _safeIdPattern = RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$');
  static final RegExp _sha256HexPattern = RegExp(r'^[0-9a-f]{64}$');
  static final RegExp _controlCharStripPattern = RegExp(r'[\x00-\x1F\x7F]');
  static const Set<String> _genericRepoSegments = <String>{
    'index',
    'manifest',
    'repo',
    'repository',
    'catalog',
    'extensions',
    'extension',
    'metadata',
    'api',
    'raw',
    'main',
    'master',
    'v1',
    'v2',
    'v3',
  };
  static final Map<String, _CachedBuiltinBundle> _builtinCache =
      <String, _CachedBuiltinBundle>{};

  final UniseerrDatabase database;
  final UniseerrConfig config;
  final Directory extensionsDirectory;
  final Directory? builtinProvidersDir;
  final ProviderPool _pool;
  final bool _ownsPool;
  final http.Client _publicHttpClient;
  final bool _ownsPublicHttpClient;
  final http.Client? _metadataHttpClient;
  final http.Client? _proxyHttpClient;
  final SecretRedactor redactor;
  final Logger _logger;
  final DateTime Function() _clock;
  final bool httpsOnly;
  final int maxRepoResponseBytes;
  final int maxRepoEntries;
  final int maxScriptBytes;

  /// Optional callback fired whenever installed extension state, approvals,
  /// flags, or settings change (used to invalidate discovery caches).
  void Function()? onChanged;

  final Map<String, Future<void>> _mutationTails = <String, Future<void>>{};
  Future<void>? _seedFuture;
  bool _seeded = false;
  bool _closed = false;

  DateTime _now() => _clock();

  /// Idempotently seeds bundled removable built-in extensions (`tmdb` and
  /// `anilist`) unless already present or tombstoned in
  /// `metadata_builtin_tombstones`.
  Future<void> ensureSeeded() {
    if (_seeded || _closed) {
      return Future<void>.value();
    }
    final existing = _seedFuture;
    if (existing != null) {
      return existing;
    }
    final future = _seedBuiltins();
    _seedFuture = future;
    return future
        .then((_) {
          _seeded = true;
        })
        .whenComplete(() {
          if (identical(_seedFuture, future)) {
            _seedFuture = null;
          }
        });
  }

  Future<List<String>> _seedBuiltins() async {
    final root = await _resolveBuiltinDirectory();
    if (root == null || !await root.exists()) {
      return const <String>[];
    }
    final tombstones = database.metadataExtensions.listBuiltinTombstones();
    final seededIds = <String>[];
    final files = <File>[];
    await for (final entity in root.list(followLinks: false)) {
      if (entity is File && path.basename(entity.path).endsWith('.js')) {
        files.add(entity);
      }
    }
    files.sort(
      (left, right) =>
          path.basename(left.path).compareTo(path.basename(right.path)),
    );
    for (final file in files) {
      final fileName = path.basename(file.path);
      final id = fileName.substring(0, fileName.length - 3);
      if (!_safeIdPattern.hasMatch(id)) {
        continue;
      }
      final existing = database.metadataExtensions.getInstalledById(id);
      if (tombstones.contains(id) ||
          (existing != null && !existing.isBuiltin)) {
        continue;
      }
      final bundle = await _loadBuiltinBundle(root, id, file);
      if (bundle == null) {
        continue;
      }
      final initialEnabled = id == 'anilist' ? config.anilistEnabled : true;
      final changed = database.metadataExtensions
          .insertOrUpgradeBuiltinIfNotTombstoned(
            id: bundle.id,
            name: bundle.manifest.name,
            version: bundle.manifest.version,
            description: bundle.manifest.description,
            manifest: bundle.manifest.toJson(),
            sha256: bundle.sha256,
            enabled: initialEnabled,
            showInDiscover: initialEnabled,
            contentRating: bundle.manifest.contentRating,
            languages: bundle.manifest.languages,
            media: bundle.manifest.media,
            hosts: bundle.manifest.hosts,
            covers: bundle.manifest.covers,
            now: _now(),
          );
      if (changed) {
        _pool.evict(bundle.id);
        seededIds.add(bundle.id);
      }
    }
    return seededIds;
  }

  Future<_CachedBuiltinBundle?> _loadBuiltinBundle(
    Directory root,
    String id,
    File file,
  ) async {
    try {
      final entityType = await FileSystemEntity.type(
        file.path,
        followLinks: false,
      );
      if (entityType != FileSystemEntityType.file) {
        return null;
      }
      final bytes = await file.readAsBytes();
      final digest = sha256.convert(bytes).toString().toLowerCase();
      final cacheKey = '${path.normalize(root.path)}|$id|$digest';
      final cached = _builtinCache[cacheKey];
      if (cached != null) {
        return cached;
      }
      final script = utf8.decode(bytes);
      final manifest = await _extractAndValidateManifest(id, script);
      if (manifest.apps.isNotEmpty && !manifest.apps.contains('uniseerr')) {
        return null;
      }
      final bundle = _CachedBuiltinBundle(
        id: id,
        script: script,
        sha256: digest,
        manifest: manifest,
      );
      _builtinCache[cacheKey] = bundle;
      return bundle;
    } on Object catch (error) {
      _logger.warning(
        'Skipping invalid built-in metadata extension "$id": '
        '${redactor.redactString(error.toString())}',
      );
      return null;
    }
  }

  Future<Directory?> _resolveBuiltinDirectory() async {
    if (builtinProvidersDir != null) {
      return builtinProvidersDir;
    }
    try {
      return await ProviderExtension.directory();
    } on NotFoundError {
      return null;
    }
  }

  // ---------------------------------------------------------------------------
  // Listing & serialization
  // ---------------------------------------------------------------------------

  /// Returns installed extensions, synced repo catalog entries, and configured
  /// repositories with all secret setting values redacted, filtered by
  /// [allowAdult].
  Future<Map<String, Object?>> listAll({required bool allowAdult}) async {
    await ensureSeeded();
    final repos = database.metadataExtensions.listRepos(allowAdult: allowAdult);
    final repoNames = <String, String>{
      for (final repo in repos) repo.id: repo.name,
    };
    final allInstalled = database.metadataExtensions.listInstalled();
    final installed = allowAdult
        ? allInstalled
        : allInstalled
              .where((record) => record.contentRating != 'adult')
              .toList(growable: false);
    final installedById = <String, MetadataExtensionRecord>{
      for (final record in installed) record.id: record,
    };
    final allEntries = database.metadataExtensions.listRepoEntries();
    final entries = allowAdult
        ? allEntries
        : allEntries
              .where((entry) => entry.contentRating != 'adult')
              .toList(growable: false);
    return <String, Object?>{
      'items': installed.map(serializeExtension).toList(growable: false),
      'available': entries
          .map(
            (entry) => _serializeRepoEntry(
              entry,
              repoName: repoNames[entry.repoId],
              installed: installedById[entry.extensionId],
            ),
          )
          .toList(growable: false),
      'repos': repos.map((repo) => repo.toJson()).toList(growable: false),
    };
  }

  /// Returns all configured metadata extension repositories with entry counts
  /// filtered by [allowAdult].
  Future<List<Map<String, Object?>>> listRepositories({
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    return database.metadataExtensions
        .listRepos(allowAdult: allowAdult)
        .map((repo) => repo.toJson())
        .toList(growable: false);
  }

  /// Serializes an installed extension without exposing raw secret settings or
  /// internal filesystem paths.
  Map<String, Object?> serializeExtension(MetadataExtensionRecord record) {
    final manifest = _tryParseManifest(record);
    final rails = manifest == null
        ? const <Map<String, Object?>>[]
        : manifest.rails
              .map(
                (rail) => <String, Object?>{
                  'id': rail.id,
                  'label': rail.label,
                  if (rail.description != null) 'description': rail.description,
                  if (rail.mediaType != null) 'mediaType': rail.mediaType,
                  if (rail.sort != null) 'sort': rail.sort,
                  'adultOnly': rail.adultOnly,
                },
              )
              .toList(growable: false);
    final settingsSchema = manifest == null
        ? const <Map<String, Object?>>[]
        : manifest.settings
              .map((field) => field.toJson())
              .toList(growable: false);
    final jpProxyPolicy = manifest?.jpProxyPolicy ?? 'never';
    final proxyConfigured = config.jpProxyUri != null;
    final effectiveUseProxy =
        record.useProxy ??
        (manifest != null &&
            (manifest.jpProxyPolicy == 'always' ||
                (manifest.jpProxyPolicy == 'preferred' && proxyConfigured)));
    final authLogin = manifest?.authLogin;
    return <String, Object?>{
      'id': record.id,
      'name': record.name,
      'version': record.version,
      'description': record.description,
      if (record.sourceRepoId != null) 'sourceRepoId': record.sourceRepoId,
      if (record.sourceUrl != null) 'sourceUrl': record.sourceUrl,
      'expectedSha256': record.expectedSha256,
      if (record.approvedSha256 != null)
        'approvedSha256': record.approvedSha256,
      if (record.trustedAt != null)
        'trustedAt': record.trustedAt!.toUtc().toIso8601String(),
      'status': record.status,
      'isBuiltin': record.isBuiltin,
      'isApproved': record.isApproved,
      'enabled': record.enabled,
      'showInDiscover': record.showInDiscover,
      'jpProxyPolicy': jpProxyPolicy,
      'useProxy': record.useProxy,
      'effectiveUseProxy': effectiveUseProxy,
      'proxyConfigured': proxyConfigured,
      if (authLogin != null)
        'authLogin': <String, Object?>{
          'label': authLogin.label,
          if (authLogin.description != null)
            'description': authLogin.description,
          'fields': authLogin.fields
              .map(
                (field) => <String, Object?>{
                  'key': field.key,
                  'label': field.label,
                  'type': field.type,
                  'required': field.required,
                },
              )
              .toList(growable: false),
          'sessionCookieSettingKey': authLogin.sessionCookieSettingKey,
          'signedIn': _hasSettingValue(
            record,
            authLogin.sessionCookieSettingKey,
          ),
        },
      'configured': isConfigured(record),
      'contentRating': record.contentRating,
      'languages': record.languages,
      'media': record.media,
      'hosts': record.hosts,
      'covers': record.covers,
      'rails': rails,
      'settingsSchema': settingsSchema,
      'settings': _serializeRedactedSettingFields(record, manifest),
      if (record.lastError != null) 'lastError': record.lastError,
      'installedAt': record.installedAt.toUtc().toIso8601String(),
      'updatedAt': record.updatedAt.toUtc().toIso8601String(),
    };
  }

  Map<String, Object?> _serializeRepoEntry(
    MetadataRepoEntryRecord entry, {
    String? repoName,
    MetadataExtensionRecord? installed,
  }) => <String, Object?>{
    'repoId': entry.repoId,
    'repoName': ?repoName,
    'id': entry.extensionId,
    'name': entry.name,
    'version': entry.version,
    'description': entry.description,
    'scriptUrl': entry.scriptUrl,
    'sha256': entry.sha256,
    'contentRating': entry.contentRating,
    'languages': entry.languages,
    'media': entry.media,
    'hosts': entry.hosts,
    'covers': entry.covers,
    'installed': installed != null,
    if (installed != null) 'installedVersion': installed.version,
    'updateAvailable':
        installed != null &&
        !installed.isBuiltin &&
        (installed.version != entry.version ||
            (entry.sha256.isNotEmpty &&
                installed.expectedSha256 != entry.sha256)),
    'updatedAt': entry.updatedAt.toUtc().toIso8601String(),
  };

  // ---------------------------------------------------------------------------
  // Repositories
  // ---------------------------------------------------------------------------

  /// Registers a new HTTPS metadata extension repository URL and immediately
  /// attempts to sync its index.
  ///
  /// When [name] is omitted or blank, a fallback name is derived from [url]
  /// and replaced by the index JSON's declared name when present. If the
  /// initial sync fails, the saved repository row is kept with `lastError`
  /// populated and `syncError` included in the returned payload.
  Future<Map<String, Object?>> addRepository({
    String? name,
    required String url,
    bool enabled = true,
    String? id,
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    final validatedUri = validateStrictPublicHttpUrl(url, httpsOnly: httpsOnly);
    if (validatedUri == null) {
      throw const ValidationError(
        'Repository url must be a valid public HTTPS URL.',
      );
    }
    final explicitName = name?.trim() ?? '';
    final hasExplicitName = explicitName.isNotEmpty;
    if (hasExplicitName &&
        (explicitName.length > 120 ||
            containsControlCharacters(explicitName))) {
      throw const ValidationError(
        'Repository name must be between 1 and 120 characters with no control characters.',
      );
    }
    final initialName = hasExplicitName
        ? explicitName
        : _deriveRepoNameFromUrl(validatedUri);
    final repoId = (id != null && id.trim().isNotEmpty)
        ? id.trim().toLowerCase()
        : sha256Hex(validatedUri.toString()).substring(0, 16);
    _validateSafeId(repoId, label: 'repository id');
    final created = database.metadataExtensions.createRepo(
      id: repoId,
      name: initialName,
      url: validatedUri.toString(),
      enabled: enabled,
      now: _now(),
    );
    try {
      final syncResult = await syncRepository(
        created.id,
        overwriteNameFromIndex: !hasExplicitName,
        allowAdult: allowAdult,
      );
      final syncedRepo = syncResult['repo']! as Map<String, Object?>;
      return <String, Object?>{
        ...syncedRepo,
        'synced': syncResult['synced'] as int? ?? 0,
      };
    } on DomainError catch (error) {
      final failedRepo =
          database.metadataExtensions.getRepoById(
            created.id,
            allowAdult: allowAdult,
          ) ??
          created;
      return <String, Object?>{
        ...failedRepo.toJson(),
        'synced': 0,
        'syncError': _safeErrorSummary(error.message),
      };
    } on Object catch (error) {
      final failedRepo =
          database.metadataExtensions.getRepoById(
            created.id,
            allowAdult: allowAdult,
          ) ??
          created;
      return <String, Object?>{
        ...failedRepo.toJson(),
        'synced': 0,
        'syncError': _safeErrorSummary(error.toString()),
      };
    }
  }

  /// Fetches, validates, and atomically indexes up to [maxRepoEntries]
  /// metadata extensions from repository [repoId] in a single SQLite
  /// transaction.
  ///
  /// All valid entries are persisted in SQLite, while returned `repo.entryCount`
  /// and `synced` are filtered by [allowAdult].
  Future<Map<String, Object?>> syncRepository(
    String repoId, {
    bool overwriteNameFromIndex = false,
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    final repo = database.metadataExtensions.getRepoById(repoId);
    if (repo == null) {
      throw NotFoundError('Extension repository "$repoId" was not found.');
    }
    final validatedUri = validateStrictPublicHttpUrl(
      repo.url,
      httpsOnly: httpsOnly,
    );
    if (validatedUri == null) {
      const message = 'Repository URL failed outbound URL policy.';
      database.metadataExtensions.setRepoError(repoId, message, now: _now());
      throw const ForbiddenError(message);
    }
    try {
      final bytes = await _fetchBoundedBytes(
        validatedUri,
        maxBytes: maxRepoResponseBytes,
        label: 'Repository index',
      );
      final Object? decoded;
      try {
        decoded = jsonDecode(utf8.decode(bytes));
      } on FormatException {
        throw const ValidationError(
          'Repository index must be valid UTF-8 JSON.',
        );
      }
      final rawEntries = _extractRepoEntryList(decoded);
      if (rawEntries.length > maxRepoEntries) {
        throw ValidationError(
          'Repository index exceeds maximum of $maxRepoEntries extensions.',
        );
      }
      final now = _now();
      final validatedEntries = <MetadataRepoEntryRecord>[];
      final seenIds = <String>{};
      for (final rawEntry in rawEntries) {
        if (rawEntry is! Map) {
          throw const ValidationError(
            'Repository index entries must be JSON objects.',
          );
        }
        final entryMap = Map<String, Object?>.from(rawEntry);
        final manifest = MetadataExtensionManifest.fromJson(entryMap);
        if (manifest.apps.isNotEmpty && !manifest.apps.contains('uniseerr')) {
          continue;
        }
        if (!seenIds.add(manifest.id)) {
          throw ValidationError(
            'Duplicate extension ID "${manifest.id}" in repository index.',
          );
        }
        final rawScriptUrl =
            entryMap['scriptUrl'] ?? entryMap['downloadUrl'] ?? entryMap['url'];
        if (rawScriptUrl is! String || rawScriptUrl.trim().isEmpty) {
          throw ValidationError(
            'Extension "${manifest.id}" is missing a valid scriptUrl.',
          );
        }
        final scriptUri = _resolveAndValidateScriptUrl(
          baseUri: validatedUri,
          rawUrl: rawScriptUrl,
          extensionId: manifest.id,
        );
        final rawSha = entryMap['sha256'];
        String normalizedSha = '';
        if (rawSha != null) {
          if (rawSha is! String) {
            throw ValidationError(
              'Extension "${manifest.id}" sha256 must be a string.',
            );
          }
          normalizedSha = rawSha.trim().toLowerCase();
          if (normalizedSha.isNotEmpty &&
              !_sha256HexPattern.hasMatch(normalizedSha)) {
            throw ValidationError(
              'Extension "${manifest.id}" declares an invalid SHA-256 digest.',
            );
          }
        }
        validatedEntries.add(
          MetadataRepoEntryRecord(
            repoId: repoId,
            extensionId: manifest.id,
            name: manifest.name,
            version: manifest.version,
            description: manifest.description,
            scriptUrl: scriptUri.toString(),
            sha256: normalizedSha,
            contentRating: manifest.contentRating,
            languages: manifest.languages,
            media: manifest.media,
            hosts: manifest.hosts,
            covers: manifest.covers,
            manifest: manifest.toJson(),
            updatedAt: now,
          ),
        );
      }
      final detectedName = _extractRepoNameFromIndex(decoded);
      final shouldUpdateName =
          detectedName != null &&
          detectedName != repo.name &&
          overwriteNameFromIndex;
      database.metadataExtensions.replaceRepoEntries(
        repoId: repoId,
        entries: validatedEntries,
        now: now,
      );
      if (shouldUpdateName) {
        database.metadataExtensions.updateRepoName(
          repoId,
          detectedName,
          now: now,
        );
      }
      final updated = database.metadataExtensions.getRepoById(
        repoId,
        allowAdult: allowAdult,
      )!;
      final visibleCount = allowAdult
          ? validatedEntries.length
          : validatedEntries
                .where((entry) => entry.contentRating != 'adult')
                .length;
      return <String, Object?>{
        'repo': updated.toJson(),
        'synced': visibleCount,
      };
    } on DomainError catch (error) {
      database.metadataExtensions.setRepoError(
        repoId,
        _safeErrorSummary(error.message),
        now: _now(),
      );
      rethrow;
    } on Object catch (error) {
      final safeMessage = _safeErrorSummary(error.toString());
      database.metadataExtensions.setRepoError(
        repoId,
        safeMessage,
        now: _now(),
      );
      throw UpstreamError('Repository sync failed: $safeMessage');
    }
  }

  /// Deletes repository [repoId] and cascades removal of its catalog entries.
  /// Installed extensions remain intact with `sourceRepoId` cleared.
  Future<void> deleteRepository(String repoId) async {
    await ensureSeeded();
    final deleted = database.metadataExtensions.deleteRepo(repoId);
    if (!deleted) {
      throw NotFoundError('Extension repository "$repoId" was not found.');
    }
  }

  // ---------------------------------------------------------------------------
  // Install, Trust Gate, flags, settings, remove, restore built-ins
  // ---------------------------------------------------------------------------

  /// Downloads and installs a third-party extension from a synced repository
  /// entry into `<CONFIG_DIR>/extensions/<id>.js` (`0600`), leaving it
  /// unapproved and disabled until an administrator passes the SHA-256 Trust
  /// Gate.
  Future<Map<String, Object?>> installFromRepo({
    String? repoId,
    required String extensionId,
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    final normalizedId = extensionId.trim().toLowerCase();
    _validateSafeId(normalizedId, label: 'extension id');
    return _runSerialized(normalizedId, () async {
      final existing = database.metadataExtensions.getInstalledById(
        normalizedId,
      );
      if (existing != null) {
        _requireAdultPolicyAllowed(
          allowAdult: allowAdult,
          contentRating: existing.contentRating,
        );
      }
      if (existing != null && existing.isBuiltin) {
        throw ConflictError(
          'Cannot overwrite built-in extension "$normalizedId". Remove it first if you intend to replace it.',
        );
      }
      final trimmedRepoId = repoId?.trim();
      final hasRepoFilter = trimmedRepoId != null && trimmedRepoId.isNotEmpty;
      final rawMatches = database.metadataExtensions
          .findRepoEntriesByExtensionId(
            normalizedId,
            repoId: hasRepoFilter ? trimmedRepoId : null,
          );
      if (rawMatches.isEmpty) {
        throw NotFoundError(
          'Extension "$normalizedId" was not found in synced repositories.',
        );
      }
      final matches = (!allowAdult && !hasRepoFilter)
          ? rawMatches
                .where((entry) => entry.contentRating != 'adult')
                .toList(growable: false)
          : rawMatches;
      if (matches.isEmpty) {
        throw const ForbiddenError(
          'Adult content is disabled for this account.',
          code: 'adult_policy_denied',
        );
      }
      if (matches.length > 1) {
        throw ValidationError(
          'Extension "$normalizedId" exists in multiple repositories; specify "repoId".',
        );
      }
      final entry = matches.single;
      _requireAdultPolicyAllowed(
        allowAdult: allowAdult,
        contentRating: entry.contentRating,
      );
      final validatedUrl = validateStrictPublicHttpUrl(
        entry.scriptUrl,
        httpsOnly: httpsOnly,
      );
      if (validatedUrl == null) {
        throw const ForbiddenError(
          'Extension script URL failed outbound URL policy.',
        );
      }
      final bytes = await _fetchBoundedBytes(
        validatedUrl,
        maxBytes: maxScriptBytes,
        label: 'Extension script',
      );
      final actualSha = sha256.convert(bytes).toString().toLowerCase();
      if (entry.sha256.isNotEmpty &&
          !constantTimeEqualsString(actualSha, entry.sha256)) {
        throw ConflictError(
          'Extension "$normalizedId" SHA-256 mismatch; refusing install.',
        );
      }
      final String script;
      try {
        script = utf8.decode(bytes);
      } on FormatException {
        throw ValidationError(
          'Extension "$normalizedId" script must be valid UTF-8.',
        );
      }
      final manifest = await _extractAndValidateManifest(normalizedId, script);
      if (manifest.id != normalizedId) {
        throw ValidationError(
          'Extension script manifest ID "${manifest.id}" does not match "$normalizedId".',
        );
      }
      _requireAdultPolicyAllowed(
        allowAdult: allowAdult,
        contentRating: manifest.contentRating,
      );

      await extensionsDirectory.create(recursive: true);
      final fileName = '$normalizedId.js';
      final targetFile = File(
        resolvePathWithinRoot(extensionsDirectory, fileName),
      );
      await atomicWriteFile(targetFile, bytes, posixMode: privateFileMode);
      _pool.evict(normalizedId);

      final saved = database.metadataExtensions.upsertInstalled(
        id: normalizedId,
        name: manifest.name,
        version: manifest.version,
        description: manifest.description,
        manifest: manifest.toJson(),
        sourceRepoId: entry.repoId,
        sourceUrl: validatedUrl.toString(),
        scriptPath: fileName,
        expectedSha256: actualSha,
        approvedSha256: null,
        trustedAt: null,
        isBuiltin: false,
        enabled: false,
        showInDiscover: false,
        settings: existing == null
            ? const <String, Object?>{}
            : _preserveSafeSettingsOnUpgrade(existing, manifest),
        contentRating: manifest.contentRating,
        languages: manifest.languages,
        media: manifest.media,
        hosts: manifest.hosts,
        covers: manifest.covers,
        lastError: null,
        now: _now(),
      );
      onChanged?.call();
      return serializeExtension(saved);
    });
  }

  /// Approves and enables [extensionId] after constant-time verifying
  /// [expectedSha256] against both the persisted digest and on-disk script
  /// bytes.
  Future<Map<String, Object?>> approveExtension(
    String extensionId, {
    required String expectedSha256,
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    final normalizedId = extensionId.trim().toLowerCase();
    _validateSafeId(normalizedId, label: 'extension id');
    return _runSerialized(normalizedId, () async {
      final record = _requireInstalled(normalizedId);
      _requireAdultPolicyAllowed(
        allowAdult: allowAdult,
        contentRating: record.contentRating,
      );
      final normalizedExpected = expectedSha256.trim().toLowerCase();
      if (!_sha256HexPattern.hasMatch(normalizedExpected)) {
        throw const ValidationError(
          'expectedSha256 must be a 64-character hex SHA-256 digest.',
        );
      }
      if (!constantTimeEqualsString(
        normalizedExpected,
        record.expectedSha256,
      )) {
        throw ConflictError(
          'Extension "$normalizedId" expectedSha256 does not match the installed digest.',
        );
      }
      final bytes = await _readScriptBytes(record);
      final actualSha = sha256.convert(bytes).toString().toLowerCase();
      if (!constantTimeEqualsString(actualSha, record.expectedSha256) ||
          !constantTimeEqualsString(actualSha, normalizedExpected)) {
        _pool.evict(normalizedId);
        final revoked = database.metadataExtensions.revokeApprovalWithError(
          normalizedId,
          'Script digest changed on disk; re-approval required.',
          expectedSha256: record.expectedSha256,
          matchApprovedSha256: true,
          approvedSha256: record.approvedSha256,
          now: _now(),
        );
        if (revoked) {
          onChanged?.call();
        }
        throw ConflictError(
          'Extension "$normalizedId" script digest changed on disk; cannot approve.',
        );
      }
      final approved = database.metadataExtensions.approveExtension(
        normalizedId,
        actualSha,
        now: _now(),
      );
      _pool.evict(normalizedId);
      onChanged?.call();
      return serializeExtension(approved);
    });
  }

  /// Updates `enabled`, `showInDiscover`, and/or `useProxy` flags for
  /// [extensionId].
  Future<Map<String, Object?>> updateExtension(
    String extensionId, {
    bool? enabled,
    bool? showInDiscover,
    bool? useProxy,
    bool clearUseProxy = false,
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    final normalizedId = extensionId.trim().toLowerCase();
    _validateSafeId(normalizedId, label: 'extension id');
    return _runSerialized(normalizedId, () async {
      final record = _requireInstalled(normalizedId);
      _requireAdultPolicyAllowed(
        allowAdult: allowAdult,
        contentRating: record.contentRating,
      );
      if ((enabled == true || showInDiscover == true) && !record.isApproved) {
        throw ForbiddenError(
          'Extension "$normalizedId" must pass Trust Gate approval before enabling or showing in Discover.',
        );
      }
      final updated = database.metadataExtensions.updateFlags(
        normalizedId,
        enabled: enabled,
        showInDiscover: showInDiscover,
        useProxy: useProxy,
        clearUseProxy: clearUseProxy,
        expectedSha256: record.expectedSha256,
        matchApprovedSha256: true,
        approvedSha256: record.approvedSha256,
        now: _now(),
      );
      _pool.evict(normalizedId);
      onChanged?.call();
      return serializeExtension(updated);
    });
  }

  /// Returns redacted per-extension settings metadata for [extensionId].
  Future<Map<String, Object?>> getExtensionSettings(
    String extensionId, {
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    final normalizedId = extensionId.trim().toLowerCase();
    _validateSafeId(normalizedId, label: 'extension id');
    final record = _requireInstalled(normalizedId);
    _requireAdultPolicyAllowed(
      allowAdult: allowAdult,
      contentRating: record.contentRating,
    );
    final manifest = _tryParseManifest(record);
    return <String, Object?>{
      'extensionId': record.id,
      'fields': _serializeRedactedSettingFields(record, manifest),
    };
  }

  /// Validates and persists setting updates against `manifest.settings`,
  /// registers secret values with [redactor], evicts the extension from
  /// [_pool], and returns redacted settings.
  Future<Map<String, Object?>> updateExtensionSettings(
    String extensionId,
    Map<String, Object?> rawBody, {
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    final normalizedId = extensionId.trim().toLowerCase();
    _validateSafeId(normalizedId, label: 'extension id');
    return _runSerialized(normalizedId, () async {
      final record = _requireInstalled(normalizedId);
      _requireAdultPolicyAllowed(
        allowAdult: allowAdult,
        contentRating: record.contentRating,
      );
      final manifest = _parseManifest(record);
      final updates =
          rawBody.length == 1 &&
              rawBody.containsKey('settings') &&
              rawBody['settings'] is Map
          ? Map<String, Object?>.from(rawBody['settings'] as Map)
          : rawBody;
      final fieldsByKey = <String, MetadataSettingField>{
        for (final field in manifest.settings) field.key: field,
      };
      final nextSettings = Map<String, Object?>.from(record.settings);
      for (final entry in updates.entries) {
        final field = fieldsByKey[entry.key];
        if (field == null) {
          throw ValidationError(
            'Unknown setting "${entry.key}" for extension "$normalizedId".',
          );
        }
        final isSensitive = field.secret || field.inject != null;
        final rawValue = entry.value;
        if (rawValue == null) {
          nextSettings.remove(field.key);
          continue;
        }
        if (isSensitive) {
          if (rawValue is! String) {
            throw ValidationError(
              'Secret setting "${field.key}" must be a string or null.',
            );
          }
          if (rawValue == redactedSettingPlaceholder) {
            continue;
          }
          if (rawValue.isEmpty) {
            nextSettings.remove(field.key);
            continue;
          }
          if (field.inject != null &&
              field.inject!.kind != 'query' &&
              containsControlCharacters(rawValue)) {
            throw ValidationError(
              'Setting "${field.key}" contains invalid control characters.',
            );
          }
          if (field.inject?.kind == 'cookie_header') {
            _registerCookieHeaderSecrets(rawValue);
          } else {
            redactor.register(rawValue);
          }
          nextSettings[field.key] = rawValue;
          continue;
        }
        switch (field.type) {
          case 'boolean':
            if (rawValue is! bool) {
              throw ValidationError(
                'Setting "${field.key}" must be a boolean.',
              );
            }
            nextSettings[field.key] = rawValue;
          case 'number':
            if (rawValue is! num || !rawValue.isFinite) {
              throw ValidationError(
                'Setting "${field.key}" must be a finite number.',
              );
            }
            nextSettings[field.key] = rawValue;
          case 'select':
            if (rawValue is! String) {
              throw ValidationError('Setting "${field.key}" must be a string.');
            }
            if (field.options.isNotEmpty && !field.options.contains(rawValue)) {
              throw ValidationError(
                'Setting "${field.key}" must be one of: ${field.options.join(', ')}.',
              );
            }
            nextSettings[field.key] = rawValue;
          default:
            if (rawValue is! String) {
              throw ValidationError('Setting "${field.key}" must be a string.');
            }
            nextSettings[field.key] = rawValue;
        }
      }
      final updated = database.metadataExtensions.updateSettings(
        normalizedId,
        nextSettings,
        now: _now(),
      );
      _pool.evict(normalizedId);
      onChanged?.call();
      return <String, Object?>{
        'extensionId': updated.id,
        'fields': _serializeRedactedSettingFields(updated, manifest),
      };
    });
  }

  /// Executes an extension's declared `manifest.auth.login` flow in Dart,
  /// storing only the resulting session cookie header on success.
  Future<Map<String, Object?>> loginExtension(
    String extensionId,
    Map<String, Object?> rawBody, {
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    final normalizedId = extensionId.trim().toLowerCase();
    _validateSafeId(normalizedId, label: 'extension id');
    return _runSerialized(normalizedId, () async {
      final record = _requireInstalled(normalizedId);
      _requireAdultPolicyAllowed(
        allowAdult: allowAdult,
        contentRating: record.contentRating,
      );
      final manifest = _parseManifest(record);
      final loginSpec = manifest.authLogin;
      if (loginSpec == null) {
        throw ValidationError(
          'Extension "$normalizedId" does not support account sign-in.',
        );
      }
      final rawCredentials =
          rawBody.length == 1 &&
              rawBody.containsKey('credentials') &&
              rawBody['credentials'] is Map
          ? Map<String, Object?>.from(rawBody['credentials'] as Map)
          : rawBody;
      final fieldsByKey = <String, MetadataAuthFieldSpec>{
        for (final field in loginSpec.fields) field.key: field,
      };
      final credentials = <String, String>{};
      for (final entry in rawCredentials.entries) {
        if (!fieldsByKey.containsKey(entry.key)) {
          throw ValidationError(
            'Unknown login field "${entry.key}" for extension "$normalizedId".',
          );
        }
        final value = entry.value;
        if (value is! String) {
          throw ValidationError('Login field "${entry.key}" must be a string.');
        }
        credentials[entry.key] = value;
      }
      for (final field in loginSpec.fields) {
        final value = credentials[field.key];
        final isBlank =
            value == null ||
            value.isEmpty ||
            (field.type == 'text' && value.trim().isEmpty);
        if (field.required && isBlank) {
          throw ValidationError('Missing required login field "${field.key}".');
        }
        if (field.type == 'secret' && value != null && value.isNotEmpty) {
          redactor.register(value);
        }
      }

      final host = await getHost(normalizedId);
      final MetadataLoginResult result;
      try {
        result = await host.invokeLogin(credentials: credentials);
      } finally {
        host.close();
      }
      if (result.ok && result.cookieHeader != null) {
        _registerCookieHeaderSecrets(result.cookieHeader!);
        final nextSettings = Map<String, Object?>.from(record.settings)
          ..[loginSpec.sessionCookieSettingKey] = result.cookieHeader!;
        final updated = database.metadataExtensions.updateSettings(
          normalizedId,
          nextSettings,
          now: _now(),
        );
        _pool.evict(normalizedId);
        onChanged?.call();
        return <String, Object?>{
          'ok': true,
          if (result.accountLabel != null) 'accountLabel': result.accountLabel,
          'fields': _serializeRedactedSettingFields(updated, manifest),
        };
      }
      return <String, Object?>{
        'ok': false,
        'challenge': result.challenge,
        'message': _safeErrorSummary(result.message ?? 'Sign-in failed.'),
      };
    });
  }

  /// Clears the stored session cookie for an extension declaring
  /// `manifest.auth.login`.
  Future<Map<String, Object?>> logoutExtension(
    String extensionId, {
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    final normalizedId = extensionId.trim().toLowerCase();
    _validateSafeId(normalizedId, label: 'extension id');
    return _runSerialized(normalizedId, () async {
      final record = _requireInstalled(normalizedId);
      _requireAdultPolicyAllowed(
        allowAdult: allowAdult,
        contentRating: record.contentRating,
      );
      final manifest = _parseManifest(record);
      final loginSpec = manifest.authLogin;
      if (loginSpec == null) {
        throw ValidationError(
          'Extension "$normalizedId" does not support account sign-in.',
        );
      }
      final nextSettings = Map<String, Object?>.from(record.settings)
        ..remove(loginSpec.sessionCookieSettingKey);
      final updated = database.metadataExtensions.updateSettings(
        normalizedId,
        nextSettings,
        now: _now(),
      );
      _pool.evict(normalizedId);
      onChanged?.call();
      return <String, Object?>{
        'ok': true,
        'fields': _serializeRedactedSettingFields(updated, manifest),
      };
    });
  }

  /// Removes [extensionId], evicting it from [_pool], deleting non-builtin
  /// script files, and tombstoning built-in extensions so they do not re-seed
  /// across restarts.
  Future<void> removeExtension(
    String extensionId, {
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    final normalizedId = extensionId.trim().toLowerCase();
    _validateSafeId(normalizedId, label: 'extension id');
    return _runSerialized(normalizedId, () async {
      final record = _requireInstalled(normalizedId);
      _requireAdultPolicyAllowed(
        allowAdult: allowAdult,
        contentRating: record.contentRating,
      );
      _pool.evict(normalizedId);
      if (!record.isBuiltin &&
          record.scriptPath != null &&
          record.scriptPath!.isNotEmpty) {
        await _deleteScriptQuietly(record.scriptPath!);
      }
      database.metadataExtensions.deleteInstalled(
        normalizedId,
        recordTombstone: record.isBuiltin,
        now: _now(),
      );
      onChanged?.call();
    });
  }

  /// Clears built-in tombstones and re-seeds any missing bundled built-in
  /// extensions, filtering returned `items` by [allowAdult].
  Future<Map<String, Object?>> restoreBuiltins({
    required bool allowAdult,
  }) async {
    database.metadataExtensions.clearBuiltinTombstones();
    _seeded = false;
    final restored = await _seedBuiltins();
    _seeded = true;
    onChanged?.call();
    final allInstalled = database.metadataExtensions.listInstalled();
    final installed = allowAdult
        ? allInstalled
        : allInstalled
              .where((record) => record.contentRating != 'adult')
              .toList(growable: false);
    return <String, Object?>{
      'restored': restored,
      'items': installed.map(serializeExtension).toList(growable: false),
    };
  }

  // ---------------------------------------------------------------------------
  // Runtime integration (CoverStore & DiscoverService)
  // ---------------------------------------------------------------------------

  /// Returns the union of lowercase `covers` hostnames across all currently
  /// enabled and approved extensions.
  Future<Set<String>> approvedCoverHosts() async {
    await ensureSeeded();
    final hosts = <String>{};
    for (final record in database.metadataExtensions.listInstalled()) {
      if (!record.enabled || !record.isApproved) {
        continue;
      }
      for (final host in record.covers) {
        hosts.add(host.toLowerCase());
      }
    }
    return hosts;
  }

  /// Returns enabled, approved extensions filtered by [allowAdult] (and
  /// optionally `showInDiscover`).
  Future<List<DiscoverableExtension>> listDiscoverableExtensions({
    required bool allowAdult,
    bool requireShowInDiscover = true,
  }) async {
    await ensureSeeded();
    final result = <DiscoverableExtension>[];
    for (final record in database.metadataExtensions.listInstalled()) {
      if (!record.enabled || !record.isApproved) {
        continue;
      }
      if (requireShowInDiscover && !record.showInDiscover) {
        continue;
      }
      if (!allowAdult && record.contentRating == 'adult') {
        continue;
      }
      final manifest = _tryParseManifest(record);
      if (manifest == null) {
        continue;
      }
      result.add(DiscoverableExtension(record: record, manifest: manifest));
    }
    return result;
  }

  /// Returns safe public metadata for enabled, approved extensions respecting
  /// [allowAdult] (never exposing settings, secrets, SHA digests, hosts,
  /// covers, or URLs).
  Future<List<Map<String, Object?>>> listDiscoverProviders({
    required bool allowAdult,
  }) async {
    final extensions = await listDiscoverableExtensions(
      allowAdult: allowAdult,
      requireShowInDiscover: false,
    );
    return <Map<String, Object?>>[
      for (final entry in extensions)
        <String, Object?>{
          'id': entry.record.id,
          'name': entry.record.name,
          'media': entry.record.media,
          'contentRating': entry.record.contentRating,
          'languages': entry.record.languages,
          'rails': <Map<String, Object?>>[
            for (final rail in entry.manifest.rails)
              if (allowAdult || !rail.adultOnly)
                <String, Object?>{
                  'id': rail.id,
                  'label': rail.label,
                  if (rail.description != null) 'description': rail.description,
                  if (rail.mediaType != null) 'mediaType': rail.mediaType,
                  if (rail.sort != null) 'sort': rail.sort,
                  'adultOnly': rail.adultOnly,
                },
          ],
          'showInDiscover': entry.record.showInDiscover,
          'isBuiltin': entry.record.isBuiltin,
        },
    ];
  }

  /// Returns whether [record] has all required settings configured (including
  /// `TMDB_API_KEY` env fallback for built-in `tmdb`).
  bool isConfigured(MetadataExtensionRecord record) {
    final manifest = _tryParseManifest(record);
    if (manifest == null) {
      return false;
    }
    final effective = resolveEffectiveSettings(record);
    for (final field in manifest.settings) {
      if (!field.required) {
        continue;
      }
      final value = effective[field.key];
      if (value == null || (value is String && value.trim().isEmpty)) {
        return false;
      }
    }
    if (record.isBuiltin && record.id == 'tmdb') {
      final apiKey = effective['apiKey'];
      return apiKey is String && apiKey.trim().isNotEmpty;
    }
    return true;
  }

  /// Resolves runtime settings for [record], applying `TMDB_API_KEY` env
  /// fallback when built-in `tmdb` has no explicit stored `apiKey`.
  Map<String, Object?> resolveEffectiveSettings(
    MetadataExtensionRecord record,
  ) {
    final effective = Map<String, Object?>.from(record.settings);
    if (record.isBuiltin && record.id == 'tmdb') {
      final stored = effective['apiKey'];
      final hasStored = stored is String && stored.trim().isNotEmpty;
      final envKey = config.tmdbApiKey;
      if (!hasStored && envKey != null && envKey.isNotEmpty) {
        effective['apiKey'] = envKey;
      }
    }
    return effective;
  }

  /// Builds a verified [MetadataExtensionHost] for an enabled, approved
  /// extension. Callers must invoke [MetadataExtensionHost.close] in `finally`.
  Future<MetadataExtensionHost> getHost(String extensionId) async {
    await ensureSeeded();
    final normalizedId = extensionId.trim().toLowerCase();
    _validateSafeId(normalizedId, label: 'extension id');
    final record = database.metadataExtensions.getInstalledById(normalizedId);
    if (record == null) {
      throw NotFoundError('Metadata extension "$normalizedId" was not found.');
    }
    if (!record.isApproved) {
      throw ForbiddenError(
        'Metadata extension "$normalizedId" is pending Trust Gate approval.',
      );
    }
    if (!record.enabled) {
      throw ForbiddenError('Metadata extension "$normalizedId" is disabled.');
    }
    final bytes = await _readScriptBytes(record);
    final actualSha = sha256.convert(bytes).toString().toLowerCase();
    if (!constantTimeEqualsString(actualSha, record.approvedSha256!) ||
        !constantTimeEqualsString(actualSha, record.expectedSha256)) {
      _pool.evict(normalizedId);
      final revoked = database.metadataExtensions.revokeApprovalWithError(
        normalizedId,
        'Script integrity check failed; re-approval required.',
        expectedSha256: record.expectedSha256,
        matchApprovedSha256: true,
        approvedSha256: record.approvedSha256,
        now: _now(),
      );
      if (revoked) {
        onChanged?.call();
      }
      throw ForbiddenError(
        'Metadata extension "$normalizedId" script integrity check failed.',
      );
    }
    final script = utf8.decode(bytes);
    final manifest = _parseManifest(record);
    final effectiveSettings = resolveEffectiveSettings(record);
    return MetadataExtensionHost(
      id: record.id,
      script: script,
      manifest: manifest,
      pool: _pool,
      client: _metadataHttpClient,
      proxyClient: _proxyHttpClient,
      jpProxyUri: config.jpProxyUri,
      allowPrivateProxyHost: true,
      useProxyOverride: record.useProxy,
      settings: effectiveSettings,
      redactor: redactor,
    );
  }

  /// Persists a redacted error summary for [extensionId] (or clears when `null`).
  void recordExtensionError(
    String extensionId,
    String? error, {
    String? expectedSha256,
    bool matchApprovedSha256 = false,
    String? approvedSha256,
  }) {
    database.metadataExtensions.setExtensionError(
      extensionId,
      error == null ? null : _safeErrorSummary(error),
      expectedSha256: expectedSha256,
      matchApprovedSha256: matchApprovedSha256,
      approvedSha256: approvedSha256,
      now: _now(),
    );
  }

  /// Releases owned HTTP clients and QuickJS isolate pool resources.
  void close() {
    _closed = true;
    if (_ownsPublicHttpClient) {
      _publicHttpClient.close();
    }
    if (_ownsPool) {
      _pool.close();
    }
  }

  // ---------------------------------------------------------------------------
  // Internal helpers
  // ---------------------------------------------------------------------------

  void _registerAllStoredSecrets() {
    for (final record in database.metadataExtensions.listInstalled()) {
      final manifest = _tryParseManifest(record);
      if (manifest == null) {
        continue;
      }
      for (final field in manifest.settings) {
        if (!field.secret && field.inject == null) {
          continue;
        }
        final value = record.settings[field.key];
        if (value is String && value.isNotEmpty) {
          if (field.inject?.kind == 'cookie_header') {
            redactor.register(value);
            try {
              final pairs = parseCookieHeaderPairs(value);
              for (final pairValue in pairs.values) {
                if (pairValue.length >= _minCookieSecretLength) {
                  redactor.register(pairValue);
                }
              }
            } on ValidationError {
              // Ignore malformed legacy stored cookie headers during startup.
            }
          } else {
            redactor.register(value);
          }
        }
      }
    }
  }

  void _registerCookieHeaderSecrets(String rawCookieHeader) {
    final pairs = parseCookieHeaderPairs(rawCookieHeader);
    redactor.register(rawCookieHeader);
    for (final pairValue in pairs.values) {
      if (pairValue.length >= _minCookieSecretLength) {
        redactor.register(pairValue);
      }
    }
  }

  static bool _hasSettingValue(MetadataExtensionRecord record, String key) {
    final value = record.settings[key];
    return value is String ? value.trim().isNotEmpty : value != null;
  }

  Map<String, Object?> _preserveSafeSettingsOnUpgrade(
    MetadataExtensionRecord existing,
    MetadataExtensionManifest nextManifest,
  ) {
    final prevManifest = _tryParseManifest(existing);
    if (prevManifest == null) {
      return const <String, Object?>{};
    }
    final prevFieldsByKey = <String, MetadataSettingField>{
      for (final field in prevManifest.settings) field.key: field,
    };
    final nextFieldsByKey = <String, MetadataSettingField>{
      for (final field in nextManifest.settings) field.key: field,
    };
    final prevManifestHosts = prevManifest.hosts.toSet();
    final nextManifestHosts = nextManifest.hosts.toSet();
    final preserved = <String, Object?>{};
    for (final entry in existing.settings.entries) {
      final prevField = prevFieldsByKey[entry.key];
      final nextField = nextFieldsByKey[entry.key];
      if (prevField == null || nextField == null) {
        continue;
      }
      final prevSensitive = prevField.secret || prevField.inject != null;
      final nextSensitive = nextField.secret || nextField.inject != null;
      if (!prevSensitive && nextSensitive) {
        continue;
      }
      if (prevSensitive) {
        if (!nextSensitive) {
          continue;
        }
        final prevInject = prevField.inject;
        final nextInject = nextField.inject;
        if (prevInject == null && nextInject != null) {
          continue;
        }
        if (prevInject != null) {
          if (nextInject == null ||
              nextInject.kind != prevInject.kind ||
              nextInject.name != prevInject.name) {
            continue;
          }
          final prevHosts = (prevInject.hosts ?? prevManifestHosts.toList())
              .toSet();
          final nextHosts = (nextInject.hosts ?? nextManifestHosts.toList())
              .toSet();
          if (!prevHosts.containsAll(nextHosts)) {
            continue;
          }
        }
      }
      preserved[entry.key] = entry.value;
    }
    return preserved;
  }

  List<Map<String, Object?>> _serializeRedactedSettingFields(
    MetadataExtensionRecord record,
    MetadataExtensionManifest? manifest,
  ) {
    if (manifest == null) {
      return const <Map<String, Object?>>[];
    }
    final result = <Map<String, Object?>>[];
    for (final field in manifest.settings) {
      final isSensitive = field.secret || field.inject != null;
      final stored = record.settings[field.key];
      final hasStored =
          stored != null && (stored is! String || stored.isNotEmpty);
      final usesEnvFallback =
          !hasStored &&
          isSensitive &&
          record.isBuiltin &&
          record.id == 'tmdb' &&
          field.key == 'apiKey' &&
          config.tmdbApiKey != null &&
          config.tmdbApiKey!.isNotEmpty;
      final hasValue = hasStored || usesEnvFallback;
      result.add(<String, Object?>{
        'key': field.key,
        'label': field.label,
        'type': field.type,
        'secret': isSensitive,
        'required': field.required,
        if (field.description != null) 'description': field.description,
        if (field.defaultValue != null) 'defaultValue': field.defaultValue,
        if (field.options.isNotEmpty) 'options': field.options,
        'hasValue': hasValue,
        'usesEnvFallback': usesEnvFallback,
        if (!isSensitive && hasStored) 'value': stored,
        if (!isSensitive && !hasStored && field.defaultValue != null)
          'value': field.defaultValue,
      });
    }
    return result;
  }

  Future<MetadataExtensionManifest> _extractAndValidateManifest(
    String id,
    String script,
  ) async {
    try {
      final rawManifest = await _pool.invoke(
        id,
        script,
        'manifest',
        const <String, Object?>{},
      );
      return MetadataExtensionManifest.fromJson(rawManifest, fallbackId: id);
    } finally {
      _pool.evict(id);
    }
  }

  Future<Uint8List> _fetchBoundedBytes(
    Uri uri, {
    required int maxBytes,
    required String label,
  }) async {
    final request = http.Request('GET', uri)..followRedirects = true;
    final http.Response response;
    try {
      final streamed = await _publicHttpClient.send(request);
      response = await http.Response.fromStream(streamed);
    } on DomainError {
      rethrow;
    } on Object catch (error) {
      throw UpstreamError(
        '$label download failed: ${_safeErrorSummary(error.toString())}',
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw UpstreamError(
        '$label request returned HTTP ${response.statusCode}.',
      );
    }
    final bytes = response.bodyBytes;
    if (bytes.isEmpty) {
      throw ValidationError('$label response was empty.');
    }
    if (bytes.length > maxBytes) {
      throw ValidationError(
        '$label exceeds maximum size limit of $maxBytes bytes.',
      );
    }
    return bytes;
  }

  Future<Uint8List> _readScriptBytes(MetadataExtensionRecord record) async {
    if (record.isBuiltin) {
      final root = await _resolveBuiltinDirectory();
      if (root == null) {
        throw NotFoundError(
          'Built-in extension directory unavailable for "${record.id}".',
        );
      }
      final file = File(resolvePathWithinRoot(root, '${record.id}.js'));
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw ConflictError(
          'Built-in extension "${record.id}" script file is missing.',
        );
      }
      return file.readAsBytes();
    }
    final scriptPath = record.scriptPath;
    if (scriptPath == null || scriptPath.isEmpty) {
      throw ConflictError('Extension "${record.id}" script is not installed.');
    }
    final file = File(resolvePathWithinRoot(extensionsDirectory, scriptPath));
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw ConflictError(
        'Extension "${record.id}" script file is missing on disk.',
      );
    }
    return file.readAsBytes();
  }

  Future<void> _deleteScriptQuietly(String scriptPath) async {
    try {
      final resolved = resolvePathWithinRoot(extensionsDirectory, scriptPath);
      final entityType = await FileSystemEntity.type(
        resolved,
        followLinks: false,
      );
      if (entityType == FileSystemEntityType.file) {
        await File(resolved).delete();
      }
    } on DomainError {
      // Never delete paths outside extensionsDirectory.
    } on FileSystemException {
      // Best-effort cleanup.
    }
  }

  Uri _resolveAndValidateScriptUrl({
    required Uri baseUri,
    required String rawUrl,
    required String extensionId,
  }) {
    if (rawUrl.isEmpty ||
        containsControlCharacters(rawUrl) ||
        rawUrl.contains(r'\')) {
      throw ValidationError(
        'Extension "$extensionId" declares a disallowed scriptUrl.',
      );
    }
    final Uri resolved;
    try {
      resolved = baseUri.resolve(rawUrl.trim());
    } on FormatException {
      throw ValidationError(
        'Extension "$extensionId" declares a malformed scriptUrl.',
      );
    }
    final validated = validateStrictPublicHttpUrl(
      resolved.toString(),
      httpsOnly: httpsOnly,
    );
    if (validated == null) {
      throw ValidationError(
        'Extension "$extensionId" declares a disallowed scriptUrl.',
      );
    }
    return validated;
  }

  String _deriveRepoNameFromUrl(Uri uri) {
    final segments = uri.pathSegments;
    for (var i = segments.length - 1; i >= 0; i--) {
      var segment = segments[i].trim();
      if (segment.isEmpty) {
        continue;
      }
      if (segment.toLowerCase().endsWith('.json')) {
        segment = segment.substring(0, segment.length - 5).trim();
      }
      if (segment.isEmpty ||
          _genericRepoSegments.contains(segment.toLowerCase())) {
        continue;
      }
      final sanitized = _sanitizeDerivedRepoName(segment);
      if (sanitized != null) {
        return sanitized;
      }
    }
    return _sanitizeDerivedRepoName(uri.host) ?? 'Repository';
  }

  String? _sanitizeDerivedRepoName(String raw) {
    final cleaned = raw.replaceAll(_controlCharStripPattern, '').trim();
    if (cleaned.isEmpty) {
      return null;
    }
    return cleaned.length <= 120 ? cleaned : cleaned.substring(0, 120);
  }

  String? _extractRepoNameFromIndex(Object? decoded) {
    if (decoded is! Map) {
      return null;
    }
    final repository = decoded['repository'];
    final candidates = <Object?>[
      decoded['name'],
      decoded['repositoryName'],
      decoded['title'],
      repository is Map ? repository['name'] : null,
    ];
    for (final candidate in candidates) {
      if (candidate is! String) {
        continue;
      }
      final trimmed = candidate.trim();
      if (trimmed.isNotEmpty &&
          trimmed.length <= 120 &&
          !containsControlCharacters(trimmed)) {
        return trimmed;
      }
    }
    return null;
  }

  List<Object?> _extractRepoEntryList(Object? decoded) {
    if (decoded is List<Object?>) {
      return decoded;
    }
    if (decoded is List) {
      return List<Object?>.from(decoded);
    }
    if (decoded is Map) {
      final raw = decoded['extensions'] ?? decoded['items'];
      if (raw is List) {
        return List<Object?>.from(raw);
      }
    }
    throw const ValidationError(
      'Repository index must be a JSON array or an object with an "extensions" array.',
    );
  }

  MetadataExtensionRecord _requireInstalled(String id) {
    final record = database.metadataExtensions.getInstalledById(id);
    if (record == null) {
      throw NotFoundError('Metadata extension "$id" was not found.');
    }
    return record;
  }

  static void _requireAdultPolicyAllowed({
    required bool allowAdult,
    required String contentRating,
  }) {
    if (!allowAdult && contentRating == 'adult') {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }
  }

  MetadataExtensionManifest _parseManifest(MetadataExtensionRecord record) {
    return MetadataExtensionManifest.fromJson(
      record.manifest,
      fallbackId: record.id,
    );
  }

  MetadataExtensionManifest? _tryParseManifest(MetadataExtensionRecord record) {
    try {
      return _parseManifest(record);
    } on ValidationError {
      return null;
    }
  }

  String _safeErrorSummary(String raw) {
    final redacted = redactor.redactString(raw).replaceAll(RegExp(r'\s+'), ' ');
    final trimmed = redacted.trim();
    if (trimmed.length <= 240) {
      return trimmed;
    }
    return '${trimmed.substring(0, 237)}...';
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

  static void _validateSafeId(String value, {required String label}) {
    if (!_safeIdPattern.hasMatch(value)) {
      throw ValidationError('Invalid $label "$value".');
    }
  }
}
