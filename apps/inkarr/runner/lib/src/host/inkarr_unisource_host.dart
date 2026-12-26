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

import '../artifact_stage_store.dart';
import '../jvm_artifact_static_scanner.dart';
import '../loaders/gated_tachi_loader.dart';
import '../trust/digest_pinned_trust_gate.dart';

/// Callback resolving a live [UnisourceSession] for a staged artifact ID.
typedef SessionResolver = Future<UnisourceSession> Function(
  String stagedId,
  Map<String, Object?> settings,
);

/// Wraps a [PublicHttpClient] so single-label and reserved internal hostnames
/// (`localhost`, `.local`, `.internal`, `.home.arpa`) are rejected before any
/// DNS lookup is issued.
final class _StrictDomainPublicHttpClient extends http.BaseClient {
  _StrictDomainPublicHttpClient(this._inner, {required this._ownsInner});

  final PublicHttpClient _inner;
  final bool _ownsInner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    validatePublicHttpUrlWithDomainPolicy(request.url.toString());
    return _inner.send(request);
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
/// trust gates, and optional JVM static scanning.
final class InkarrUnisourceHost {
  InkarrUnisourceHost({
    required Directory cacheRootDirectory,
    PublicHttpClient? publicClient,
    UnisourceTrustGate? trustGate,
    this.allowJvmExtensions = false,
    this.jvmScanner = const JvmArtifactStaticScanner(),
    this.stageStore,
    TachiHostRuntime? tachiHostRuntime,
    SecretRedactor? redactor,
    this._sessionResolver,
  }) : redactor = redactor ?? SecretRedactor(),
       publicClient = _StrictDomainPublicHttpClient(
         publicClient ??
             PublicHttpClient(
               maxRedirects: 0,
               timeout: defaultHttpTimeout,
               maxResponseBytes: defaultMaxResponseBytes,
             ),
         ownsInner: publicClient == null,
       ),
       trustGate = trustGate ?? DigestPinnedTrustGate(),
       ephemeralCache = ArtifactCache(
         Directory(path.join(cacheRootDirectory.path, 'unisource-artifacts')),
       ) {
    final byteCache = FileArtifactByteCache(
      Directory(path.join(cacheRootDirectory.path, 'unisource-byte-cache')),
    );

    final rawAidokuLoader = AidokuUnisourceLoader(
      client: this.publicClient,
      providerFactory: () =>
          AidokuSourceProvider(httpClient: this.publicClient),
      cache: byteCache,
    );
    final aidokuLoader = TrustedAidokuLoader(
      inner: rawAidokuLoader,
      trust: this.trustGate,
      cache: byteCache,
    );

    final paperbackLoader = PaperbackUnisourceLoader(
      client: this.publicClient,
      siteClient: this.publicClient,
      artifacts: ephemeralCache,
      trust: this.trustGate,
      cache: byteCache,
    );

    final mangayomiLoader = MangayomiUnisourceLoader(
      client: this.publicClient,
      siteClient: this.publicClient,
      artifacts: ephemeralCache,
      trust: this.trustGate,
      itemTypes: const <MangayomiItemType>[MangayomiItemType.manga],
      cache: byteCache,
    );

    final capturingTachiRuntime = CapturingTachiHostRuntime(
      tachiHostRuntime ?? CatalogOnlyTachiHostRuntime(this.publicClient),
      _tachiArtifactUrls,
    );
    final rawTachiLoader = TachiUnisourceLoader(
      host: capturingTachiRuntime,
      trust: this.trustGate,
      cache: byteCache,
    );
    final tachiLoader = GatedTachiLoader(
      inner: rawTachiLoader,
      allowJvmExtensions: allowJvmExtensions,
      jvmScanner: jvmScanner,
      resolveDownloadUrl: _tachiArtifactUrls.lookup,
      cache: byteCache,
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
  final bool allowJvmExtensions;
  final JvmArtifactStaticScanner jvmScanner;
  final ArtifactStageStore? stageStore;
  final SecretRedactor redactor;
  final SessionResolver? _sessionResolver;

  late final UnisourceRegistry registry;
  final TachiArtifactUrlIndex _tachiArtifactUrls = TachiArtifactUrlIndex();
  final Map<String, UnisourceCatalogEntry> _catalogEntriesByKey =
      <String, UnisourceCatalogEntry>{};
  final Map<String, UnisourceSession> _sessionsByStagedId =
      <String, UnisourceSession>{};
  final Map<String, String> _sessionSettingsHashByStagedId = <String, String>{};
  final Map<String, Future<UnisourceSession>> _openingSessions =
      <String, Future<UnisourceSession>>{};
  final Map<String, int> _sessionGenerations = <String, int>{};
  final Map<String, (String ecosystem, List<Uri> trustKeys, String sha256)>
  _stagedApprovals =
      <String, (String ecosystem, List<Uri> trustKeys, String sha256)>{};

  int _bumpSessionGeneration(String stagedId) {
    final next = (_sessionGenerations[stagedId] ?? 0) + 1;
    _sessionGenerations[stagedId] = next;
    return next;
  }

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
  void registerSession(String stagedId, UnisourceSession session) {
    _sessionsByStagedId[stagedId] = session;
  }

  /// Records trust approval for a staged artifact when the host uses
  /// [DigestPinnedTrustGate]. Never auto-approves Tachi signing keys.
  void recordStagedApproval(
    String stagedId,
    StageArtifactRequest request,
    String actualSha256,
  ) {
    final normalizedEcosystem = request.ecosystem.trim().toLowerCase();
    if (normalizedEcosystem == tachiEcosystem) {
      return;
    }
    final gate = trustGate;
    if (gate is DigestPinnedTrustGate) {
      final artifactId = request.artifactId.trim();
      final trustKeys = <Uri>[
        stagedArtifactTrustKey(normalizedEcosystem, artifactId),
      ];
      final cachedEntry =
          _catalogEntriesByKey[_catalogCacheKey(
            normalizedEcosystem,
            artifactId,
          )];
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
        gate.approve(normalizedEcosystem, trustKey, actualSha256);
      }
      _stagedApprovals[stagedId] = (
        normalizedEcosystem,
        trustKeys,
        actualSha256,
      );
    }
  }

  /// Revokes trust approval previously recorded for [stagedId].
  void revokeStagedApproval(String stagedId) {
    _bumpSessionGeneration(stagedId);
    final approval = _stagedApprovals.remove(stagedId);
    final gate = trustGate;
    if (approval != null && gate is DigestPinnedTrustGate) {
      final (ecosystem, trustKeys, sha256Digest) = approval;
      for (final trustKey in trustKeys) {
        gate.revoke(ecosystem, trustKey, sha256Digest);
      }
    }
  }

  /// Closes any live session associated with [stagedId] and removes it.
  Future<void> closeSession(String stagedId) async {
    _bumpSessionGeneration(stagedId);
    final session = _sessionsByStagedId.remove(stagedId);
    _sessionSettingsHashByStagedId.remove(stagedId);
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

  /// Resolves an active [UnisourceSession] for [stagedId].
  Future<UnisourceSession> resolveSession(
    String stagedId, {
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    final safeId = validateSafeIdentifier(stagedId, fieldName: 'stagedId');
    _registerSecretSettings(settings);
    final settingsHash = _canonicalSettingsHash(settings);
    final existing = _sessionsByStagedId[safeId];
    if (existing != null) {
      final cachedHash = _sessionSettingsHashByStagedId[safeId];
      if (cachedHash == null || cachedHash == settingsHash) {
        return existing;
      }
      _bumpSessionGeneration(safeId);
      _sessionsByStagedId.remove(safeId);
      _sessionSettingsHashByStagedId.remove(safeId);
      await existing.close();
    }
    final generation = _sessionGenerations[safeId] ?? 0;
    final openingKey = '$safeId|$settingsHash|$generation';
    final inFlight = _openingSessions[openingKey];
    if (inFlight != null) {
      return inFlight;
    }
    final resolver = _sessionResolver;
    if (resolver != null) {
      return resolver(safeId, settings);
    }

    final future = _openAndCacheSession(
      safeId: safeId,
      settings: settings,
      settingsHash: settingsHash,
      generation: generation,
    );
    _openingSessions[openingKey] = future;
    try {
      return await future;
    } finally {
      if (identical(_openingSessions[openingKey], future)) {
        unawaited(_openingSessions.remove(openingKey));
      }
    }
  }

  Future<UnisourceSession> _openAndCacheSession({
    required String safeId,
    required Map<String, Object?> settings,
    required String settingsHash,
    required int generation,
  }) async {
    final store = stageStore;
    if (store == null) {
      throw NotFoundError('No active session for staged artifact "$safeId".');
    }
    final staged = await store.loadArtifact(safeId);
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
        if ((_sessionGenerations[safeId] ?? 0) != generation) {
          await primary.close();
          throw ConflictError(
            'Session for staged artifact "$safeId" was invalidated while opening.',
          );
        }
        _sessionsByStagedId[safeId] = primary;
        _sessionSettingsHashByStagedId[safeId] = settingsHash;
        return primary;
    }
  }

  /// Releases all hosted sessions and owned HTTP clients.
  Future<void> close() async {
    for (final stagedId in <String>{
      ..._sessionsByStagedId.keys,
      ..._sessionGenerations.keys,
      ..._openingSessions.keys.map((key) => key.split('|').first),
    }) {
      _bumpSessionGeneration(stagedId);
    }
    final sessions = _sessionsByStagedId.values.toList(growable: false);
    _sessionsByStagedId.clear();
    _sessionSettingsHashByStagedId.clear();
    for (final session in sessions) {
      await session.close();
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
