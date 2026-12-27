import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:unisource/aidoku.dart';
import 'package:unisource/mangayomi.dart';
import 'package:unisource/paperback.dart';
import 'package:unisource/tachi.dart';
import 'package:unisource/unisource.dart';
import 'package:unisource_runner/unisource_runner.dart';

import 'artifact_stage_store.dart';
import 'digest_pinned_trust_gate.dart';
import 'gated_tachi_loader.dart';
import 'jvm_artifact_static_scanner.dart';

final RegExp _sha256HexPattern = RegExp(r'^[0-9a-f]{64}$');

const Set<String> _strippedFallbackResponseHeaders = <String>{
  'content-encoding',
  'content-length',
  'transfer-encoding',
};

final class _SessionSlot {
  int generation = 0;
  UnisourceSession? session;
  String? settingsHash;
  Future<UnisourceSession>? opening;
  String? openingSettingsHash;
  int openingGeneration = -1;
}

final class _StagedCacheMetadata {
  _StagedCacheMetadata({required this.sha256, Set<String>? byteCacheKeys})
    : byteCacheKeys = byteCacheKeys ?? <String>{};

  final String sha256;
  final Set<String> byteCacheKeys;
}

/// Wraps a [PublicHttpClient] so single-label and reserved internal hostnames
/// (`localhost`, `.local`, `.internal`, `.home.arpa`) are rejected before any
/// DNS lookup is issued, optionally falling back through an
/// [OutboundHttpExecutor] on HTTP 403/451 when `JP_PROXY_URL` is configured.
final class _StrictDomainPublicHttpClient extends http.BaseClient {
  _StrictDomainPublicHttpClient(
    this._inner, {
    required this._ownsInner,
    this._fallbackExecutor,
  });

  final PublicHttpClient _inner;
  final bool _ownsInner;
  final OutboundHttpExecutor? _fallbackExecutor;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final validatedUri = validatePublicHttpUrlWithDomainPolicy(
      request.url.toString(),
    );
    final executor = _fallbackExecutor;
    if (executor == null || executor.jpProxyUri == null) {
      return _inner.send(request);
    }

    final bodyBytes = await request.finalize().toBytes();
    final directRequest = http.Request(request.method, validatedUri)
      ..followRedirects = request.followRedirects
      ..headers.addAll(request.headers);
    if (bodyBytes.isNotEmpty) {
      directRequest.bodyBytes = bodyBytes;
    }

    final directResponse = await _inner.send(directRequest);
    if (directResponse.statusCode != HttpStatus.forbidden &&
        directResponse.statusCode != HttpStatus.unavailableForLegalReasons) {
      return directResponse;
    }

    try {
      await directResponse.stream
          .listen((_) {}, onError: (Object _) {}, cancelOnError: true)
          .cancel();
    } on Object {
      // Ignore drain errors before falling back through JP proxy.
    }

    final fallbackResult = await executor.execute(
      url: validatedUri.toString(),
      method: request.method,
      headers: request.headers,
      bodyBytes: bodyBytes.isEmpty ? null : bodyBytes,
      allowedHosts: <String>[validatedUri.host],
      jpProxyPolicy: JpProxyPolicy.always,
      maxBytes: InkarrUnisourceHost.defaultMaxResponseBytes,
      followRedirects: false,
    );
    if (request.followRedirects &&
        isHttpRedirectStatus(fallbackResult.statusCode)) {
      throw const UpstreamError('Too many redirects.');
    }
    final sanitizedHeaders = <String, String>{
      for (final entry in fallbackResult.headers.entries)
        if (!_strippedFallbackResponseHeaders.contains(entry.key.toLowerCase()))
          entry.key: entry.value,
    };
    return http.StreamedResponse(
      Stream<List<int>>.value(fallbackResult.bodyBytes),
      fallbackResult.statusCode,
      contentLength: fallbackResult.bodyBytes.length,
      headers: sanitizedHeaders,
      request: request,
    );
  }

  @override
  void close() {
    if (_ownsInner) {
      _inner.close();
    }
  }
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
       publicClient = _StrictDomainPublicHttpClient(
         publicClient ??
             PublicHttpClient(
               maxRedirects: 0,
               timeout: defaultHttpTimeout,
               maxResponseBytes: defaultMaxResponseBytes,
             ),
         ownsInner: publicClient == null,
         fallbackExecutor: httpExecutor,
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
  final Map<String, _SessionSlot> _sessionSlots = <String, _SessionSlot>{};
  final Map<String, (String ecosystem, List<Uri> trustKeys, String sha256)>
  _stagedApprovals =
      <String, (String ecosystem, List<Uri> trustKeys, String sha256)>{};
  final Map<String, _StagedCacheMetadata> _stagedCacheMetadata =
      <String, _StagedCacheMetadata>{};

  _SessionSlot _slotFor(String stagedId) =>
      _sessionSlots.putIfAbsent(stagedId, _SessionSlot.new);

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
  /// subsequent `resolveSession` with different settings closes and replaces
  /// the registered session.
  void registerSession(
    String stagedId,
    UnisourceSession session, {
    Map<String, Object?>? settings,
  }) {
    final slot = _slotFor(stagedId);
    slot
      ..generation += 1
      ..opening = null
      ..openingSettingsHash = null
      ..openingGeneration = -1
      ..session = session
      ..settingsHash = settings == null
          ? null
          : _canonicalSettingsHash(settings);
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

  /// Revokes trust approval previously recorded for [stagedId].
  void revokeStagedApproval(String stagedId) {
    final slot = _sessionSlots[stagedId];
    UnisourceSession? sessionToClose;
    if (slot != null) {
      sessionToClose = slot.session;
      slot
        ..generation += 1
        ..opening = null
        ..openingSettingsHash = null
        ..openingGeneration = -1
        ..session = null
        ..settingsHash = null;
    }
    if (sessionToClose != null) {
      try {
        unawaited(sessionToClose.close().catchError((Object _) {}));
      } on Object {
        // Best-effort cleanup when approval is revoked synchronously.
      }
    }
    final approval = _stagedApprovals.remove(stagedId);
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
    final metadata = _stagedCacheMetadata.remove(stagedId);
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

  /// Closes any live session associated with [stagedId] and removes its slot.
  Future<void> closeSession(String stagedId) async {
    final slot = _sessionSlots.remove(stagedId);
    if (slot == null) {
      return;
    }
    slot
      ..generation += 1
      ..opening = null
      ..openingSettingsHash = null
      ..openingGeneration = -1;
    final session = slot.session;
    slot
      ..session = null
      ..settingsHash = null;
    if (session != null) {
      await session.close();
    }
  }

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
      return validateSafeIdentifier(entry.id, fieldName: 'entry.id');
    } on ValidationError {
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
      } else if (prefix.length > 96) {
        prefix = prefix.substring(0, 96);
      }
      final digest = sha256
          .convert(utf8.encode(entry.id))
          .toString()
          .substring(0, 12);
      return '${prefix}_$digest';
    }
  }

  static String _fragmentOrTail(String rawId) {
    final hashIndex = rawId.lastIndexOf('#');
    return hashIndex >= 0 ? rawId.substring(hashIndex + 1) : rawId;
  }

  /// Resolves an active [UnisourceSession] for [stagedId], coalescing
  /// concurrent opens with identical settings and closing superseded runtimes
  /// cleanly whenever settings change.
  Future<UnisourceSession> resolveSession(
    String stagedId, {
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    final safeId = validateSafeIdentifier(stagedId, fieldName: 'stagedId');
    _registerSecretSettings(settings);
    final settingsHash = _canonicalSettingsHash(settings);
    final slot = _slotFor(safeId);

    final existing = slot.session;
    if (existing != null &&
        (slot.settingsHash == null || slot.settingsHash == settingsHash)) {
      return existing;
    }

    final inFlight = slot.opening;
    if (inFlight != null &&
        slot.openingSettingsHash == settingsHash &&
        slot.openingGeneration == slot.generation) {
      return inFlight;
    }

    final generation = ++slot.generation;
    final previousSession = slot.session;
    slot
      ..session = null
      ..settingsHash = null;

    final future = _openAndCacheSession(
      safeId: safeId,
      slot: slot,
      previousSession: previousSession,
      settings: settings,
      settingsHash: settingsHash,
      generation: generation,
    );
    slot
      ..opening = future
      ..openingSettingsHash = settingsHash
      ..openingGeneration = generation;
    try {
      return await future;
    } finally {
      if (identical(slot.opening, future)) {
        slot
          ..opening = null
          ..openingSettingsHash = null
          ..openingGeneration = -1;
      }
    }
  }

  Future<UnisourceSession> _openAndCacheSession({
    required String safeId,
    required _SessionSlot slot,
    required UnisourceSession? previousSession,
    required Map<String, Object?> settings,
    required String settingsHash,
    required int generation,
  }) async {
    if (previousSession != null) {
      await previousSession.close();
    }
    if (slot.generation != generation) {
      throw ConflictError(
        'Session for staged artifact "$safeId" was invalidated while opening.',
      );
    }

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
        if (slot.generation != generation ||
            !identical(_sessionSlots[safeId], slot)) {
          await primary.close();
          throw ConflictError(
            'Session for staged artifact "$safeId" was invalidated while opening.',
          );
        }
        slot
          ..session = primary
          ..settingsHash = settingsHash;
        return primary;
    }
  }

  /// Releases all hosted sessions and owned HTTP clients.
  Future<void> close() async {
    final slots = _sessionSlots.values.toList(growable: false);
    _sessionSlots.clear();
    final sessionsToClose = <UnisourceSession>[];
    for (final slot in slots) {
      slot
        ..generation += 1
        ..opening = null
        ..openingSettingsHash = null
        ..openingGeneration = -1;
      final session = slot.session;
      slot
        ..session = null
        ..settingsHash = null;
      if (session != null) {
        sessionsToClose.add(session);
      }
    }
    for (final session in sessionsToClose) {
      try {
        await session.close();
      } on Object {
        // Best-effort close so remaining sessions and publicClient are released.
      }
    }
    publicClient.close();
  }

  void _registerSecretSettings(Map<String, Object?> raw) {
    for (final entry in raw.entries) {
      final value = entry.value;
      if (value is! String || value.isEmpty) {
        continue;
      }
      final lowerKey = entry.key.toLowerCase();
      final isSecretKey =
          isSecretLikeSettingKey(entry.key) ||
          lowerKey.contains('apikey') ||
          lowerKey.contains('api_key');
      if (isSecretKey) {
        redactor.register(value);
      }
    }
  }

  static String _canonicalSettingsHash(Map<String, Object?> settings) {
    if (settings.isEmpty) {
      return '';
    }
    final keys = settings.keys.toList(growable: false)..sort();
    final ordered = <String, Object?>{
      for (final key in keys) key: settings[key],
    };
    return sha256.convert(utf8.encode(jsonEncode(ordered))).toString();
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
    try {
      final values = <String, Object>{};
      final secrets = <String, String>{};
      for (final entry in raw.entries) {
        final value = entry.value;
        if (value == null) {
          continue;
        }
        final lowerKey = entry.key.toLowerCase();
        final isSecretKey =
            isSecretLikeSettingKey(entry.key) ||
            lowerKey.contains('apikey') ||
            lowerKey.contains('api_key');
        if (isSecretKey && value is String) {
          redactor.register(value);
          secrets[entry.key] = value;
        } else {
          values[entry.key] = value;
        }
      }
      return SettingsSnapshot(
        values: SettingsSnapshot.valuesFromJson(values),
        secrets: secrets,
      );
    } on FormatException catch (error) {
      throw ValidationError('Invalid session settings: ${error.message}');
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
