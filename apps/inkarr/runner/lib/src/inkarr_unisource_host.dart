import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:unisource/aidoku.dart';
import 'package:unisource/mangayomi.dart';
import 'package:unisource/paperback.dart';
import 'package:unisource/tachi.dart';
import 'package:unisource/unisource.dart' hide isSecretLikeSettingKey;
import 'package:unisource_runner/unisource_runner.dart'
    hide isSecretLikeSettingKey;

import 'artifact_stage_store.dart';
import 'digest_pinned_trust_gate.dart';
import 'gated_tachi_loader.dart';
import 'jvm_artifact_static_scanner.dart';
import 'session_lease_pool.dart';
import 'strict_domain_http_client.dart';

final RegExp _sha256HexPattern = RegExp(r'^[0-9a-f]{64}$');

final class _StagedCacheMetadata {
  _StagedCacheMetadata({required this.sha256, Set<String>? byteCacheKeys})
    : byteCacheKeys = byteCacheKeys ?? <String>{};

  final String sha256;
  final Set<String> byteCacheKeys;
}

/// Multi-ecosystem [UnisourceRegistry] host wiring Aidoku (WASM), Paperback
/// (QuickJS), Mangayomi (JS/manga), and gated Tachi/Mihon (JVM) with
/// SSRF-hardened `PublicHttpClient`, ephemeral artifact cache, fail-closed
/// trust gates, optional `JP_PROXY_URL` 403/451 fallback, and optional JVM
/// static scanning.
final class InkarrUnisourceHost {
  InkarrUnisourceHost({
    required Directory cacheRootDirectory,
    PublicHttpClient? publicClient,
    OutboundHttpExecutor? httpExecutor,
    UnisourceTrustGate? trustGate,
    this.allowJvmExtensions = false,
    this.jvmScanner = const JvmArtifactStaticScanner(),
    this.stageStore,
    TachiHostRuntime? tachiHostRuntime,
    SecretRedactor? redactor,
  }) : redactor = redactor ?? SecretRedactor(),
       publicClient = StrictDomainPublicHttpClient(
         publicClient ??
             PublicHttpClient(
               maxRedirects: 0,
               timeout: defaultHttpTimeout,
               maxResponseBytes: defaultMaxResponseBytes,
             ),
         ownsInner: publicClient == null,
         fallbackExecutor: httpExecutor,
         requestTimeout: defaultHttpTimeout,
         maxResponseBytes: defaultMaxResponseBytes,
       ),
       trustGate = trustGate ?? DigestPinnedTrustGate(),
       ephemeralCache = ArtifactCache(
         Directory(path.join(cacheRootDirectory.path, 'unisource-artifacts')),
       ),
       _byteCache = FileArtifactByteCache(
         Directory(path.join(cacheRootDirectory.path, 'unisource-byte-cache')),
       ) {
    final rawAidokuLoader = AidokuUnisourceLoader(
      client: this.publicClient,
      providerFactory: () =>
          AidokuSourceProvider(httpClient: this.publicClient),
      cache: _byteCache,
    );
    final aidokuLoader = TrustedAidokuLoader(
      inner: rawAidokuLoader,
      trust: this.trustGate,
      cache: _byteCache,
    );

    final paperbackLoader = PaperbackUnisourceLoader(
      client: this.publicClient,
      siteClient: this.publicClient,
      artifacts: ephemeralCache,
      trust: this.trustGate,
      cache: _byteCache,
    );

    final mangayomiLoader = MangayomiUnisourceLoader(
      client: this.publicClient,
      siteClient: this.publicClient,
      artifacts: ephemeralCache,
      trust: this.trustGate,
      itemTypes: const <MangayomiItemType>[MangayomiItemType.manga],
      cache: _byteCache,
    );

    final capturingTachiRuntime = CapturingTachiHostRuntime(
      tachiHostRuntime ?? CatalogOnlyTachiHostRuntime(this.publicClient),
      _tachiArtifactUrls,
    );
    final rawTachiLoader = TachiUnisourceLoader(
      host: capturingTachiRuntime,
      trust: this.trustGate,
      cache: _byteCache,
    );
    final tachiLoader = GatedTachiLoader(
      inner: rawTachiLoader,
      allowJvmExtensions: allowJvmExtensions,
      jvmScanner: jvmScanner,
      resolveDownloadUrl: _tachiArtifactUrls.lookup,
      cache: _byteCache,
    );

    registry = UnisourceRegistry(<UnisourceLoader>[
      aidokuLoader,
      paperbackLoader,
      mangayomiLoader,
      tachiLoader,
    ]);
  }

  static const Duration defaultHttpTimeout = Duration(seconds: 30);
  static const int defaultMaxResponseBytes = 64 * 1024 * 1024;
  static const int maxCachedCatalogEntries = 2048;

  final http.Client publicClient;
  final UnisourceTrustGate trustGate;
  final ArtifactCache ephemeralCache;
  final FileArtifactByteCache _byteCache;
  final bool allowJvmExtensions;
  final JvmArtifactStaticScanner jvmScanner;
  final ArtifactStageStore? stageStore;
  final SecretRedactor redactor;

  late final UnisourceRegistry registry;
  final TachiArtifactUrlIndex _tachiArtifactUrls = TachiArtifactUrlIndex();
  final Map<String, UnisourceCatalogEntry> _catalogEntriesByKey =
      <String, UnisourceCatalogEntry>{};
  late final SessionLeasePool _sessions = SessionLeasePool(redactor: redactor);
  final Map<String, (String ecosystem, List<Uri> trustKeys, String sha256)>
  _stagedApprovals =
      <String, (String ecosystem, List<Uri> trustKeys, String sha256)>{};
  final Map<String, _StagedCacheMetadata> _stagedCacheMetadata =
      <String, _StagedCacheMetadata>{};

  /// All registered ecosystem identifiers in declaration order.
  List<String> get ecosystems => List<String>.unmodifiable(registry.ecosystems);

  /// Fails closed if [ecosystem] is unknown or disabled by host policy.
  void ensureEcosystemEnabled(String ecosystem) {
    final normalized = ecosystem.trim().toLowerCase();
    if (!registry.supports(normalized)) {
      throw ValidationError('Unsupported ecosystem: "$ecosystem".');
    }
    if (normalized == tachiEcosystem && !allowJvmExtensions) {
      throw const ForbiddenError(
        'Tachi/Mihon JVM extensions are disabled (ALLOW_JVM_EXTENSIONS=false).',
      );
    }
  }

  /// Registers a pre-opened [UnisourceSession] under [stagedId].
  ///
  /// When [settings] is provided, pins the slot to those settings so a
  /// subsequent `resolveSession` or `withLeasedSession` with different settings
  /// detaches and replaces the registered session.
  @visibleForTesting
  void registerSession(
    String stagedId,
    UnisourceSession session, {
    Map<String, Object?>? settings,
  }) {
    _sessions.register(
      stagedId,
      session,
      settingsHash: settings == null ? null : _canonicalSettingsHash(settings),
    );
  }

  /// Records trust approval for a staged artifact when the host uses
  /// [DigestPinnedTrustGate], and records cache metadata for cleanup on
  /// deletion. Never auto-approves Tachi signing keys.
  void recordStagedApproval(
    String stagedId,
    StageArtifactRequest request,
    String actualSha256,
  ) {
    final normalizedEcosystem = request.ecosystem.trim().toLowerCase();
    final artifactId = request.artifactId.trim();
    final normalizedSha = actualSha256.trim().toLowerCase();
    final cachedEntry =
        _catalogEntriesByKey[_catalogCacheKey(normalizedEcosystem, artifactId)];
    _stagedCacheMetadata[stagedId] = _StagedCacheMetadata(
      sha256: normalizedSha,
      byteCacheKeys: <String>{
        '$normalizedEcosystem:$artifactId:$normalizedSha',
        if (cachedEntry != null && cachedEntry.cacheKey.isNotEmpty)
          cachedEntry.cacheKey,
      },
    );

    if (normalizedEcosystem == tachiEcosystem) {
      return;
    }
    final gate = trustGate;
    if (gate is DigestPinnedTrustGate) {
      final trustKeys = <Uri>[
        stagedArtifactTrustKey(normalizedEcosystem, artifactId),
      ];
      var addedRepoTrustKey = false;
      final repoUrl = cachedEntry?.repositoryUrl;
      if (repoUrl != null && repoUrl.isNotEmpty) {
        final parsedRepo = Uri.tryParse(repoUrl);
        if (parsedRepo != null &&
            parsedRepo.hasScheme &&
            parsedRepo.host.isNotEmpty) {
          final fragments = <String>{
            ...cachedEntry!.sourceIds,
            if (cachedEntry.extra['sourceId'] is String)
              cachedEntry.extra['sourceId'] as String,
            artifactId,
          };
          for (final fragment in fragments) {
            if (fragment.isNotEmpty) {
              trustKeys.add(parsedRepo.replace(fragment: fragment));
              addedRepoTrustKey = true;
            }
          }
        }
      }
      if (!addedRepoTrustKey && normalizedEcosystem == 'paperback') {
        trustKeys.add(Uri(fragment: artifactId));
      }
      for (final trustKey in trustKeys) {
        gate.approve(normalizedEcosystem, trustKey, normalizedSha);
      }
      _stagedApprovals[stagedId] = (
        normalizedEcosystem,
        trustKeys,
        normalizedSha,
      );
    }
  }

  /// Revokes trust approval previously recorded for [stagedId] and detaches
  /// its session so any in-flight leased RPC finishes before closing.
  void revokeStagedApproval(String stagedId) {
    final safeId = validateSafeIdentifier(stagedId, fieldName: 'stagedId');
    _sessions.detachAndRetire(safeId);
    final approval = _stagedApprovals.remove(safeId);
    final gate = trustGate;
    if (approval != null && gate is DigestPinnedTrustGate) {
      final (ecosystem, trustKeys, sha256Digest) = approval;
      for (final trustKey in trustKeys) {
        gate.revoke(ecosystem, trustKey, sha256Digest);
      }
    }
  }

  /// Removes cached `unisource-byte-cache` and `unisource-artifacts` entries
  /// associated with [stagedId], ignoring missing files and symlinks.
  Future<void> pruneArtifactCaches(String stagedId) async {
    final safeId = validateSafeIdentifier(stagedId, fieldName: 'stagedId');
    final metadata = _stagedCacheMetadata.remove(safeId);
    if (metadata == null) {
      return;
    }
    for (final cacheKey in metadata.byteCacheKeys) {
      final stillReferenced = _stagedCacheMetadata.values.any(
        (other) => other.byteCacheKeys.contains(cacheKey),
      );
      if (!stillReferenced) {
        _byteCache.remove(cacheKey);
      }
    }
    if (!_sha256HexPattern.hasMatch(metadata.sha256)) {
      return;
    }
    final shaStillReferenced = _stagedCacheMetadata.values.any(
      (other) => other.sha256 == metadata.sha256,
    );
    if (shaStillReferenced) {
      return;
    }
    final objectsDirectory = Directory(
      path.join(ephemeralCache.root.path, 'objects'),
    );
    if (await FileSystemEntity.type(
          objectsDirectory.path,
          followLinks: false,
        ) !=
        FileSystemEntityType.directory) {
      return;
    }
    try {
      await for (final entity in objectsDirectory.list(
        recursive: false,
        followLinks: false,
      )) {
        final type = await FileSystemEntity.type(
          entity.path,
          followLinks: false,
        );
        if (type != FileSystemEntityType.directory) {
          continue;
        }
        final objectFile = File(
          path.join(entity.path, '${metadata.sha256}.bin'),
        );
        if (await FileSystemEntity.type(objectFile.path, followLinks: false) ==
            FileSystemEntityType.file) {
          try {
            await objectFile.delete();
          } on FileSystemException {
            // Best-effort cleanup of deleted artifact cache entry.
          }
        }
      }
    } on FileSystemException {
      // Best-effort cleanup of ephemeral artifact cache.
    }
  }

  /// Detaches any live session associated with [stagedId] and closes it once
  /// all in-flight leased RPCs complete.
  Future<void> closeSession(String stagedId) => _sessions.closeSlot(stagedId);

  /// Fetches normalized extension catalog listings from [repositoryUrl] for
  /// [ecosystem] under strict public HTTP(S) policy.
  Future<List<Map<String, Object?>>> fetchCatalog({
    required String ecosystem,
    required String repositoryUrl,
    CancellationToken? cancel,
  }) async {
    final normalizedEcosystem = ecosystem.trim().toLowerCase();
    ensureEcosystemEnabled(normalizedEcosystem);
    final validatedUri = validatePublicHttpUrlWithDomainPolicy(repositoryUrl);
    final loader = registry.loaderFor(normalizedEcosystem)!;

    final warnings = <String>[];
    final entries = await loader.fetchCatalogs(
      <String>[validatedUri.toString()],
      onWarning: warnings.add,
      cancel: cancel,
    );
    if (entries.isEmpty && warnings.isNotEmpty) {
      final combined = warnings.join('; ');
      if (combined.contains('was not admitted')) {
        throw ForbiddenError(combined, code: 'trust_denied');
      }
      throw UpstreamError(combined);
    }
    final serialized = entries
        .map(_serializeCatalogEntry)
        .toList(growable: false);
    for (final entry in entries) {
      _cacheCatalogEntry(entry);
    }
    return serialized;
  }

  /// Acquires a leased [UnisourceSession] for [stagedId], coalescing
  /// concurrent opens with identical settings and deferring `session.close()`
  /// if approval is revoked while [action] is running.
  Future<T> withLeasedSession<T>(
    String stagedId,
    Future<T> Function(UnisourceSession session) action, {
    Map<String, Object?> settings = const <String, Object?>{},
  }) {
    _registerSecretSettings(settings);
    final settingsHash = _canonicalSettingsHash(settings);
    return _sessions.withLease(
      stagedId,
      settingsHash: settingsHash,
      openSession: () => _openSession(stagedId, settings),
      action: action,
    );
  }

  /// Resolves an active [UnisourceSession] for [stagedId], coalescing
  /// concurrent opens with identical settings and replacing superseded runtimes
  /// whenever settings change.
  @visibleForTesting
  Future<UnisourceSession> resolveSession(
    String stagedId, {
    Map<String, Object?> settings = const <String, Object?>{},
  }) {
    _registerSecretSettings(settings);
    final settingsHash = _canonicalSettingsHash(settings);
    return _sessions.resolve(
      stagedId,
      settingsHash: settingsHash,
      openSession: () => _openSession(stagedId, settings),
    );
  }

  Future<UnisourceSession> _openSession(
    String stagedId,
    Map<String, Object?> settings,
  ) async {
    final safeId = validateSafeIdentifier(stagedId, fieldName: 'stagedId');
    final store = stageStore;
    if (store == null) {
      throw NotFoundError('No active session for staged artifact "$safeId".');
    }
    // GatedTachiLoader.openArtifact runs jvmScanner.assertSafeAsync right below.
    final staged = await store.loadArtifact(safeId, verifyJvmPayload: false);
    ensureEcosystemEnabled(staged.ecosystem);

    final loader = registry.loaderFor(staged.ecosystem)!;
    final cachedEntry = staged.ecosystem == 'aidoku'
        ? null
        : _catalogEntriesByKey[_catalogCacheKey(
            staged.ecosystem,
            staged.artifactId,
          )];
    final entry =
        cachedEntry ??
        UnisourceCatalogEntry(
          id: staged.artifactId,
          name: staged.artifactId,
          ecosystem: staged.ecosystem,
          version: '0',
          cacheKey: '${staged.ecosystem}:${staged.artifactId}:${staged.sha256}',
        );
    final cacheMetadata = _stagedCacheMetadata.putIfAbsent(
      safeId,
      () => _StagedCacheMetadata(sha256: staged.sha256),
    );
    cacheMetadata.byteCacheKeys.add(entry.cacheKey);

    final typedSettings = _toSettingsSnapshot(settings);
    final outcome = await loader.openArtifact(
      entry,
      staged.bytes,
      typedSettings,
    );
    switch (outcome) {
      case SourceFailed<List<UnisourceSession>>(:final SourceFailure failure):
        throw mapSourceFailureToDomainError(failure);
      case SourceSuccess<List<UnisourceSession>>(
        :final List<UnisourceSession> value,
      ):
        if (value.isEmpty) {
          throw const UpstreamError(
            'Extension package opened without exposing any sessions.',
          );
        }
        final primary = value.first;
        for (var index = 1; index < value.length; index++) {
          await value[index].close();
        }
        return primary;
    }
  }

  /// Releases all hosted sessions and owned HTTP clients.
  Future<void> close() async {
    await _sessions.closeAll();
    publicClient.close();
  }

  void _cacheCatalogEntry(UnisourceCatalogEntry entry) {
    final safeId = _safeExternalIdFor(entry);
    final key = _catalogCacheKey(entry.ecosystem, safeId);
    _catalogEntriesByKey.remove(key);
    while (_catalogEntriesByKey.length >= maxCachedCatalogEntries) {
      _catalogEntriesByKey.remove(_catalogEntriesByKey.keys.first);
    }
    _catalogEntriesByKey[key] = entry;
  }

  static String _catalogCacheKey(String ecosystem, String id) =>
      '${ecosystem.trim().toLowerCase()}:$id';

  static String _safeExternalIdFor(UnisourceCatalogEntry entry) {
    try {
      final candidate = validateSafeIdentifier(entry.id, fieldName: 'entry.id');
      if (candidate.length <= 105) {
        return candidate;
      }
    } on ValidationError {
      // Fall through to deterministic hash-truncated identifier.
    }
    final firstSourceId = entry.sourceIds
        .map((sourceId) => sourceId.trim())
        .firstWhere((sourceId) => sourceId.isNotEmpty, orElse: () => '');
    final rawTail = firstSourceId.isNotEmpty
        ? firstSourceId
        : _fragmentOrTail(entry.id);
    var prefix = rawTail
        .replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_')
        .replaceAll(RegExp(r'\.{2,}'), '_')
        .replaceFirst(RegExp(r'^[^A-Za-z0-9]+'), '');
    if (prefix.isEmpty) {
      prefix = 'ext';
    } else if (prefix.length > 92) {
      prefix = prefix.substring(0, 92);
    }
    final digest = sha256
        .convert(utf8.encode(entry.id))
        .toString()
        .substring(0, 12);
    return '${prefix}_$digest';
  }

  static String _fragmentOrTail(String rawId) {
    final hashIndex = rawId.lastIndexOf('#');
    return hashIndex >= 0 ? rawId.substring(hashIndex + 1) : rawId;
  }

  void _registerSecretSettings(Map<String, Object?> raw) {
    for (final secretValue in collectSecretSettingValues(raw)) {
      redactor.registerEphemeral(secretValue);
    }
  }

  static String _canonicalSettingsHash(Map<String, Object?> settings) {
    if (settings.isEmpty) {
      return '';
    }
    final normalized = _normalizeForCanonicalHash(settings);
    return sha256.convert(utf8.encode(jsonEncode(normalized))).toString();
  }

  static Object? _normalizeForCanonicalHash(Object? value) {
    if (value is Map) {
      final keys = value.keys.whereType<String>().toList(growable: false)
        ..sort();
      return <String, Object?>{
        for (final key in keys) key: _normalizeForCanonicalHash(value[key]),
      };
    }
    if (value is List) {
      return value.map(_normalizeForCanonicalHash).toList(growable: false);
    }
    return value;
  }

  Map<String, Object?> _serializeCatalogEntry(UnisourceCatalogEntry entry) {
    final downloadUrl =
        _nonEmptyString(entry.extra['downloadUrl']) ??
        _nonEmptyString(entry.extra['bundleUrl']) ??
        _nonEmptyString(entry.extra['sourceCodeUrl']) ??
        _nonEmptyString(entry.extra['jarUrl']) ??
        _nonEmptyString(entry.extra['apkUrl']) ??
        (entry.ecosystem == tachiEcosystem
            ? _nonEmptyString(_tachiArtifactUrls.lookup(entry))
            : null);
    if (downloadUrl == null && entry.ecosystem == tachiEcosystem) {
      throw UpstreamError(
        'Tachi catalog entry "${entry.id}" is missing a resolved artifact downloadUrl.',
      );
    }
    return <String, Object?>{
      'id': _safeExternalIdFor(entry),
      'name': entry.name,
      'ecosystem': entry.ecosystem,
      'version': entry.version,
      'downloadUrl': downloadUrl,
      'languages': entry.languages,
      'contentRating': entry.contentRating.name,
      'apiFamily': entry.apiFamily,
      if (entry.iconUrl != null) 'iconUrl': entry.iconUrl,
      if (entry.repositoryUrl != null) 'repositoryUrl': entry.repositoryUrl,
    };
  }

  SettingsSnapshot _toSettingsSnapshot(Map<String, Object?> raw) {
    if (raw.isEmpty) {
      return SettingsSnapshot();
    }
    _registerSecretSettings(raw);
    try {
      final values = <String, Object>{};
      final secrets = <String, String>{};
      _partitionSettings(
        raw,
        prefix: '',
        insideSecretKey: false,
        values: values,
        secrets: secrets,
      );
      return SettingsSnapshot(
        values: SettingsSnapshot.valuesFromJson(values),
        secrets: secrets,
      );
    } on FormatException catch (error) {
      throw ValidationError('Invalid session settings: ${error.message}');
    }
  }

  void _partitionSettings(
    Map<Object?, Object?> raw, {
    required String prefix,
    required bool insideSecretKey,
    required Map<String, Object> values,
    required Map<String, String> secrets,
  }) {
    for (final entry in raw.entries) {
      final key = entry.key;
      final value = entry.value;
      if (key is! String || value == null) {
        continue;
      }
      final fullKey = prefix.isEmpty ? key : '$prefix.$key';
      final isSecret = insideSecretKey || isSecretLikeSettingKey(key);
      if (value is Map) {
        _partitionSettings(
          value,
          prefix: fullKey,
          insideSecretKey: isSecret,
          values: values,
          secrets: secrets,
        );
        continue;
      }
      if (isSecret) {
        if (value is String) {
          secrets[fullKey] = value;
        } else if (value is List) {
          for (var index = 0; index < value.length; index++) {
            final item = value[index];
            if (item is String) {
              secrets['$fullKey[$index]'] = item;
            } else if (item is Map) {
              _partitionSettings(
                item,
                prefix: '$fullKey[$index]',
                insideSecretKey: true,
                values: values,
                secrets: secrets,
              );
            }
          }
        }
        continue;
      }
      values[fullKey] = value;
    }
  }
}

String? _nonEmptyString(Object? value) {
  if (value is String && value.isNotEmpty) {
    return value;
  }
  return null;
}

/// Maps a typed [SourceFailure] from `unisource_api` to an HTTP [DomainError].
DomainError mapSourceFailureToDomainError(
  SourceFailure failure,
) => switch (failure) {
  TrustFailure() => ForbiddenError(failure.message, code: 'trust_denied'),
  ArtifactIncompatibleFailure() => ValidationError(
    failure.message,
    code: failure.code,
  ),
  UnsupportedApiFailure() => UnsupportedMediaTypeError(
    failure.message,
    code: failure.code,
  ),
  CapabilityUnavailableFailure() => UnsupportedMediaTypeError(
    failure.message,
    code: failure.code,
  ),
  StaleReferenceFailure() => ConflictError(failure.message, code: failure.code),
  InteractionRequiredFailure() => ForbiddenError(
    failure.message,
    code: failure.code,
  ),
  RuntimeUnavailableFailure() => ServiceUnavailableError(
    failure.message,
    code: failure.code,
  ),
  WorkerRestartedFailure() => ServiceUnavailableError(
    failure.message,
    code: failure.code,
  ),
  TimeoutFailure() => UpstreamError(failure.message, code: failure.code),
  CancelledFailure() => UpstreamError(failure.message, code: failure.code),
  ProtocolViolationFailure() => UpstreamError(
    failure.message,
    code: failure.code,
  ),
  SourceErrorFailure() => UpstreamError(failure.message, code: failure.code),
};
