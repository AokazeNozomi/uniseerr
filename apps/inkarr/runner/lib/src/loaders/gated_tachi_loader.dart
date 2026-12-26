import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:unisource/tachi.dart';
import 'package:unisource/unisource.dart';

import '../jvm_artifact_static_scanner.dart';

/// Gatekeeper wrapping [TachiUnisourceLoader] that fails closed with
/// [ForbiddenError] when `ALLOW_JVM_EXTENSIONS` is disabled and enforces
/// [JvmArtifactStaticScanner] before opening any JVM/DEX artifact when enabled.
final class GatedTachiLoader extends UnisourceLoader {
  GatedTachiLoader({
    required this.inner,
    required this.allowJvmExtensions,
    this.jvmScanner = const JvmArtifactStaticScanner(),
    this.resolveDownloadUrl,
    super.cache,
    super.settingsFor,
    super.onSettings,
  });

  final UnisourceLoader inner;
  final bool allowJvmExtensions;
  final JvmArtifactStaticScanner jvmScanner;
  final String? Function(UnisourceCatalogEntry entry)? resolveDownloadUrl;

  @override
  String get ecosystem => tachiEcosystem;

  void _ensureEnabled() {
    if (!allowJvmExtensions) {
      throw const ForbiddenError(
        'Tachi/Mihon JVM extensions are disabled (ALLOW_JVM_EXTENSIONS=false).',
      );
    }
  }

  @override
  Future<List<UnisourceCatalogEntry>> fetchCatalogs(
    List<String> repositoryUrls, {
    void Function(String warning)? onWarning,
    CancellationToken? cancel,
  }) async {
    _ensureEnabled();
    final entries = await inner.fetchCatalogs(
      repositoryUrls,
      onWarning: onWarning,
      cancel: cancel,
    );
    final resolver = resolveDownloadUrl;
    if (resolver == null) {
      return entries;
    }
    return entries
        .map((entry) => _attachDownloadUrl(entry, resolver))
        .toList(growable: false);
  }

  static UnisourceCatalogEntry _attachDownloadUrl(
    UnisourceCatalogEntry entry,
    String? Function(UnisourceCatalogEntry entry) resolver,
  ) {
    final existing = _nonEmptyString(entry.extra['downloadUrl']);
    if (existing != null) {
      return entry;
    }
    final resolved = _nonEmptyString(resolver(entry));
    if (resolved == null) {
      return entry;
    }
    return UnisourceCatalogEntry(
      id: entry.id,
      name: entry.name,
      ecosystem: entry.ecosystem,
      version: entry.version,
      cacheKey: entry.cacheKey,
      languages: entry.languages,
      contentKinds: entry.contentKinds,
      contentRating: entry.contentRating,
      iconUrl: entry.iconUrl,
      repositoryUrl: entry.repositoryUrl,
      apiFamily: entry.apiFamily,
      sourceIds: entry.sourceIds,
      extra: <String, Object?>{...entry.extra, 'downloadUrl': resolved},
    );
  }

  @override
  Future<SourceOutcome<Uint8List>> downloadArtifact(
    UnisourceCatalogEntry entry, {
    CancellationToken? cancel,
  }) {
    _ensureEnabled();
    return inner.downloadArtifact(entry, cancel: cancel);
  }

  @override
  Future<SourceOutcome<List<UnisourceSession>>> openArtifact(
    UnisourceCatalogEntry entry,
    Uint8List bytes,
    SettingsSnapshot settings, {
    CancellationToken? cancel,
  }) async {
    _ensureEnabled();
    await jvmScanner.assertSafeAsync(bytes);
    return inner.openArtifact(entry, bytes, settings, cancel: cancel);
  }

  static String? _nonEmptyString(Object? value) =>
      value is String && value.isNotEmpty ? value : null;
}

/// Bounded index of exact APK/JAR download URLs parsed from Tachi `index.json`
/// responses so [GatedTachiLoader] and catalog serialization emit accurate
/// `downloadUrl` values instead of `null`.
final class TachiArtifactUrlIndex {
  static const int maxEntries = 2048;

  final Map<String, String> _byExactKey = <String, String>{};
  final Map<String, String> _byPackageAndKind = <String, String>{};

  void recordIndexBytes(Uri indexUri, Uint8List bytes) {
    if (indexUri.pathSegments.isEmpty ||
        indexUri.pathSegments.last != 'index.json') {
      return;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      return;
    }
    final repositoryBase = tachiRepositoryBase(indexUri);
    final syntheticRepository = TachiRepository(
      baseUrl: repositoryBase,
      name: 'index',
      signingKeyFingerprint: '0' * 64,
    );
    final List<TachiPackageListing> listings;
    try {
      listings = parseTachiIndex(syntheticRepository, decoded);
    } on TachiCatalogException {
      return;
    }
    final baseKey = repositoryBase.toString();
    for (final listing in listings) {
      final jarUrl = listing.jarUrl?.toString();
      if (jarUrl != null && jarUrl.isNotEmpty) {
        _put(
          _byExactKey,
          '$baseKey|${listing.packageId}|${listing.versionCode}|${TachiArtifactKind.jar.name}',
          jarUrl,
        );
        _put(
          _byPackageAndKind,
          '$baseKey|${listing.packageId}|${TachiArtifactKind.jar.name}',
          jarUrl,
        );
      }
      final apkUrl = listing.apkUrl?.toString();
      if (apkUrl != null && apkUrl.isNotEmpty) {
        _put(
          _byExactKey,
          '$baseKey|${listing.packageId}|${listing.versionCode}|${TachiArtifactKind.apk.name}',
          apkUrl,
        );
        _put(
          _byPackageAndKind,
          '$baseKey|${listing.packageId}|${TachiArtifactKind.apk.name}',
          apkUrl,
        );
      }
    }
  }

  String? lookup(UnisourceCatalogEntry entry) {
    final repositoryUrl = entry.repositoryUrl;
    if (repositoryUrl == null || repositoryUrl.isEmpty) {
      return null;
    }
    final parsedRepository = Uri.tryParse(repositoryUrl);
    if (parsedRepository == null) {
      return null;
    }
    final baseKey = tachiRepositoryBase(parsedRepository).toString();
    final kind = (entry.extra['artifactKind'] as String?) ?? entry.apiFamily;
    if (kind == null || kind.isEmpty) {
      return null;
    }
    final versionCode = entry.extra['versionCode'];
    if (versionCode != null) {
      final exact = _byExactKey['$baseKey|${entry.id}|$versionCode|$kind'];
      if (exact != null) {
        return exact;
      }
    }
    return _byPackageAndKind['$baseKey|${entry.id}|$kind'];
  }

  static void _put(Map<String, String> target, String key, String value) {
    target.remove(key);
    while (target.length >= maxEntries) {
      target.remove(target.keys.first);
    }
    target[key] = value;
  }
}

/// Wraps any [TachiHostRuntime] so fetched `index.json` responses populate
/// [TachiArtifactUrlIndex] with exact resolved JAR/APK URLs.
final class CapturingTachiHostRuntime implements TachiHostRuntime {
  CapturingTachiHostRuntime(this._inner, this._artifactUrls);

  final TachiHostRuntime _inner;
  final TachiArtifactUrlIndex _artifactUrls;

  @override
  TachiFetch get fetch => (Uri uri) async {
    final bytes = await _inner.fetch(uri);
    _artifactUrls.recordIndexBytes(uri, bytes);
    return bytes;
  };

  @override
  TachiArtifactPolicy get policy => _inner.policy;

  @override
  SourceOutcome<TachiRuntime> runtime() => _inner.runtime();
}

/// Default [TachiHostRuntime] that supports SSRF-hardened catalog fetching
/// with signing-key pinning while reporting runtime unavailable when no JVM
/// worker process is configured on this host.
final class CatalogOnlyTachiHostRuntime implements TachiHostRuntime {
  CatalogOnlyTachiHostRuntime(this._client);

  final http.Client _client;

  @override
  TachiFetch get fetch => (Uri uri) async {
    validatePublicHttpUrlWithDomainPolicy(uri.toString());
    final response = await _client.get(uri);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw UpstreamError(
        'Tachi catalog request to $uri failed with HTTP ${response.statusCode}.',
      );
    }
    return response.bodyBytes;
  };

  @override
  TachiArtifactPolicy get policy => const TachiArtifactPolicy();

  @override
  SourceOutcome<TachiRuntime> runtime() => const SourceFailed<TachiRuntime>(
    RuntimeUnavailableFailure(
      'Tachi JVM worker runtime is not configured on this runner.',
    ),
  );
}
