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
import 'metadata_extension_settings_service.dart';
import 'metadata_repo_sync_service.dart';
import 'portal_serializers.dart';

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

/// Coordinates UniSeerr's removable QuickJS metadata extensions, built-in
/// seeding, Trust Gate approval, integrity verification, isolated
/// [MetadataExtensionHost] creation, repository sync, and redacted settings.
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
    repoSyncService = MetadataRepoSyncService(
      database: database,
      publicHttpClient: _publicHttpClient,
      ensureSeeded: ensureSeeded,
      safeErrorSummary: _safeErrorSummary,
      clock: _clock,
      httpsOnly: httpsOnly,
      maxRepoResponseBytes: maxRepoResponseBytes,
      maxRepoEntries: maxRepoEntries,
    );
    settingsService = MetadataExtensionSettingsService(
      database: database,
      config: config,
      pool: _pool,
      redactor: this.redactor,
      ensureSeeded: ensureSeeded,
      runSerialized: _mutationQueue.run,
      requireInstalled: _requireInstalled,
      getHost: getHost,
      safeErrorSummary: _safeErrorSummary,
      clock: _clock,
      notifyChanged: () => onChanged?.call(),
    );
    settingsService.registerAllStoredSecrets();
  }

  static const int defaultMaxRepoResponseBytes = 8 * 1024 * 1024;
  static const int defaultMaxRepoEntries = 5000;
  static const int defaultMaxScriptBytes = 2 * 1024 * 1024;
  static const String redactedSettingPlaceholder =
      MetadataExtensionSettingsService.redactedSettingPlaceholder;

  static final RegExp _sha256HexPattern = RegExp(r'^[0-9a-f]{64}$');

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

  late final MetadataRepoSyncService repoSyncService;
  late final MetadataExtensionSettingsService settingsService;

  /// Optional callback fired whenever installed extension state, approvals,
  /// flags, or settings change.
  void Function()? onChanged;

  final KeyedAsyncSerialQueue _mutationQueue = KeyedAsyncSerialQueue();
  final Map<String, _CachedBuiltinBundle> _builtinCache =
      <String, _CachedBuiltinBundle>{};
  Future<void>? _seedFuture;
  bool _seeded = false;
  bool _closed = false;

  DateTime _now() => _clock();

  /// Idempotently seeds bundled removable built-in extensions (`tmdb` and
  /// `anilist`) unless already present or tombstoned.
  Future<void> ensureSeeded() {
    if (_seeded || _closed) {
      return Future<void>.value();
    }
    final existing = _seedFuture;
    if (existing != null) {
      return existing;
    }
    late final Future<void> future;
    future = _mutationQueue
        .run('__builtins__', () async {
          if (_seeded || _closed) {
            return;
          }
          await _seedBuiltins();
          _seeded = true;
        })
        .whenComplete(() {
          if (identical(_seedFuture, future)) {
            _seedFuture = null;
          }
        });
    _seedFuture = future;
    return future;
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
      if (!PortalSerializers.safeIdPattern.hasMatch(id)) {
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

  Future<List<Map<String, Object?>>> listRepositories({
    required bool allowAdult,
  }) => repoSyncService.listRepositories(allowAdult: allowAdult);

  Future<Map<String, Object?>> addRepository({
    String? name,
    required String url,
    bool enabled = true,
    String? id,
    required bool allowAdult,
  }) => repoSyncService.addRepository(
    name: name,
    url: url,
    enabled: enabled,
    id: id,
    allowAdult: allowAdult,
  );

  Future<Map<String, Object?>> syncRepository(
    String repoId, {
    bool overwriteNameFromIndex = false,
    required bool allowAdult,
  }) => repoSyncService.syncRepository(
    repoId,
    overwriteNameFromIndex: overwriteNameFromIndex,
    allowAdult: allowAdult,
  );

  Future<void> deleteRepository(String repoId) =>
      repoSyncService.deleteRepository(repoId);

  Future<Map<String, Object?>> getExtensionSettings(
    String extensionId, {
    required bool allowAdult,
  }) =>
      settingsService.getExtensionSettings(extensionId, allowAdult: allowAdult);

  Future<Map<String, Object?>> updateExtensionSettings(
    String extensionId,
    Map<String, Object?> rawBody, {
    required bool allowAdult,
  }) => settingsService.updateExtensionSettings(
    extensionId,
    rawBody,
    allowAdult: allowAdult,
  );

  Future<Map<String, Object?>> loginExtension(
    String extensionId,
    Map<String, Object?> rawBody, {
    required bool allowAdult,
  }) => settingsService.loginExtension(
    extensionId,
    rawBody,
    allowAdult: allowAdult,
  );

  Future<Map<String, Object?>> logoutExtension(
    String extensionId, {
    required bool allowAdult,
  }) => settingsService.logoutExtension(extensionId, allowAdult: allowAdult);

  bool isConfigured(MetadataExtensionRecord record) =>
      settingsService.isConfigured(record);

  Map<String, Object?> resolveEffectiveSettings(
    MetadataExtensionRecord record,
  ) => settingsService.resolveEffectiveSettings(record);

  /// Serializes an installed extension without exposing raw secret settings or
  /// internal filesystem paths.
  Map<String, Object?> serializeExtension(MetadataExtensionRecord record) {
    final manifest = MetadataExtensionSettingsService.tryParseManifest(record);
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
          'signedIn': MetadataExtensionSettingsService.hasSettingValue(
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
      'settings': settingsService.serializeRedactedSettingFields(
        record,
        manifest,
      ),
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
  // Install, Trust Gate, flags, remove, restore built-ins
  // ---------------------------------------------------------------------------

  Future<Map<String, Object?>> installFromRepo({
    String? repoId,
    required String extensionId,
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    final normalizedId = PortalSerializers.validateSafeId(
      extensionId,
      label: 'extension id',
    );
    return _mutationQueue.run(normalizedId, () async {
      final existing = database.metadataExtensions.getInstalledById(
        normalizedId,
      );
      if (existing != null) {
        MetadataExtensionSettingsService.requireAdultPolicyAllowed(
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
      MetadataExtensionSettingsService.requireAdultPolicyAllowed(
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
      final bytes = await repoSyncService.fetchBoundedBytes(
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
      MetadataExtensionSettingsService.requireAdultPolicyAllowed(
        allowAdult: allowAdult,
        contentRating: manifest.contentRating,
      );

      await extensionsDirectory.create(recursive: true);
      final fileName = '$normalizedId.js';
      final targetFile = File(
        await resolvePathWithinRootAsync(extensionsDirectory, fileName),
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
            : settingsService.preserveSafeSettingsOnUpgrade(existing, manifest),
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

  Future<Map<String, Object?>> approveExtension(
    String extensionId, {
    required String expectedSha256,
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    final normalizedId = PortalSerializers.validateSafeId(
      extensionId,
      label: 'extension id',
    );
    return _mutationQueue.run(normalizedId, () async {
      final record = _requireInstalled(normalizedId);
      MetadataExtensionSettingsService.requireAdultPolicyAllowed(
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

  Future<Map<String, Object?>> updateExtension(
    String extensionId, {
    bool? enabled,
    bool? showInDiscover,
    bool? useProxy,
    bool clearUseProxy = false,
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    final normalizedId = PortalSerializers.validateSafeId(
      extensionId,
      label: 'extension id',
    );
    return _mutationQueue.run(normalizedId, () async {
      final record = _requireInstalled(normalizedId);
      MetadataExtensionSettingsService.requireAdultPolicyAllowed(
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

  Future<void> removeExtension(
    String extensionId, {
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    final normalizedId = PortalSerializers.validateSafeId(
      extensionId,
      label: 'extension id',
    );
    return _mutationQueue.run(normalizedId, () async {
      final record = _requireInstalled(normalizedId);
      MetadataExtensionSettingsService.requireAdultPolicyAllowed(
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

  Future<Map<String, Object?>> restoreBuiltins({required bool allowAdult}) {
    return _mutationQueue.run('__builtins__', () async {
      _seeded = false;
      database.metadataExtensions.clearBuiltinTombstones();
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
    });
  }

  // ---------------------------------------------------------------------------
  // Runtime integration (CoverStore & DiscoverService)
  // ---------------------------------------------------------------------------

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
      final manifest = MetadataExtensionSettingsService.tryParseManifest(
        record,
      );
      if (manifest == null) {
        continue;
      }
      result.add(DiscoverableExtension(record: record, manifest: manifest));
    }
    return result;
  }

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

  Future<MetadataExtensionHost> getHost(String extensionId) async {
    await ensureSeeded();
    final normalizedId = PortalSerializers.validateSafeId(
      extensionId,
      label: 'extension id',
    );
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
    final manifest = MetadataExtensionSettingsService.parseManifest(record);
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

  void close() {
    _closed = true;
    if (_ownsPublicHttpClient) {
      _publicHttpClient.close();
    }
    if (_ownsPool) {
      _pool.close();
    }
  }

  Future<MetadataExtensionManifest> _extractAndValidateManifest(
    String id,
    String script,
  ) async {
    final validationPool = ProviderPool(workers: 1, maxInactiveEngines: 1);
    try {
      final rawManifest = await validationPool.invoke(
        id,
        script,
        'manifest',
        const <String, Object?>{},
      );
      return MetadataExtensionManifest.fromJson(rawManifest, fallbackId: id);
    } finally {
      validationPool.close();
    }
  }

  Future<Uint8List> _readScriptBytes(MetadataExtensionRecord record) async {
    if (record.isBuiltin) {
      final root = await _resolveBuiltinDirectory();
      if (root == null) {
        throw NotFoundError(
          'Built-in extension directory unavailable for "${record.id}".',
        );
      }
      final file = File(
        await resolvePathWithinRootAsync(root, '${record.id}.js'),
      );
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
    final file = File(
      await resolvePathWithinRootAsync(extensionsDirectory, scriptPath),
    );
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
      final resolved = await resolvePathWithinRootAsync(
        extensionsDirectory,
        scriptPath,
      );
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

  MetadataExtensionRecord _requireInstalled(String id) {
    final record = database.metadataExtensions.getInstalledById(id);
    if (record == null) {
      throw NotFoundError('Metadata extension "$id" was not found.');
    }
    return record;
  }

  String _safeErrorSummary(String raw) {
    final redacted = redactor.redactString(raw).replaceAll(RegExp(r'\s+'), ' ');
    final trimmed = redacted.trim();
    if (trimmed.length <= 240) {
      return trimmed;
    }
    return '${trimmed.substring(0, 237)}...';
  }
}
