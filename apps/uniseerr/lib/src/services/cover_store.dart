import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:uniseerr_providers/uniseerr_providers.dart';

import '../domain/adult_policy.dart';
import '../domain/media_identity.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'integration_service.dart';

/// Cached raster image response returned by [CoverStore].
@immutable
final class ServedCover {
  const ServedCover({required this.bytes, required this.contentType});

  final Uint8List bytes;
  final String contentType;
}

final class _CoverMetadata {
  const _CoverMetadata({
    required this.token,
    required this.canonicalKey,
    required this.isAdult,
    this.remoteUrl,
    this.instanceId,
    this.fulfillmentCoverRef,
    this.contentType,
  });

  factory _CoverMetadata.fromJson(Map<String, Object?> json) {
    return _CoverMetadata(
      token: json['token'] as String,
      canonicalKey: json['canonicalKey'] as String,
      isAdult: json['isAdult'] == true,
      remoteUrl: json['remoteUrl'] as String?,
      instanceId: json['instanceId'] as String?,
      fulfillmentCoverRef: json['fulfillmentCoverRef'] as String?,
      contentType: json['contentType'] as String?,
    );
  }

  final String token;
  final String canonicalKey;
  final bool isAdult;
  final String? remoteUrl;
  final String? instanceId;
  final String? fulfillmentCoverRef;
  final String? contentType;

  _CoverMetadata withRatchetedAdult(bool nextIsAdult, {String? contentType}) {
    return _CoverMetadata(
      token: token,
      canonicalKey: canonicalKey,
      isAdult: isAdult || nextIsAdult,
      remoteUrl: remoteUrl,
      instanceId: instanceId,
      fulfillmentCoverRef: fulfillmentCoverRef,
      contentType: contentType ?? this.contentType,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'token': token,
    'canonicalKey': canonicalKey,
    'isAdult': isAdult,
    if (remoteUrl != null) 'remoteUrl': remoteUrl,
    if (instanceId != null) 'instanceId': instanceId,
    if (fulfillmentCoverRef != null) 'fulfillmentCoverRef': fulfillmentCoverRef,
    if (contentType != null) 'contentType': contentType,
  };
}

/// Opaque 64-hex token cover proxy and disk cache under
/// `<CONFIG_DIR>/image_cache/`.
///
/// Restricts outbound fetches strictly to official clean CDNs
/// declared by installed providers or
/// configured `inkarr`/`phonarr`/`jellyfin`/`komga` origins, verifies raster
/// magic bytes with [detectRasterImage], and enforces [AdultPolicy] BEFORE
/// fetching or returning image bytes.
class CoverStore {
  static const int defaultMaxImageBytes = 10 * 1024 * 1024;

  CoverStore({
    required String configDir,
    required this.database,
    required this.integrationService,
    http.Client? publicHttpClient,
    this._internalHttpClient,
    this._allowedCoverHostsProvider,
    SecretRedactor? redactor,
    Logger? logger,
    this.maxImageBytes = defaultMaxImageBytes,
    this.maxTokens = 10000,
    this.indexSaveDebounce = const Duration(milliseconds: 250),
    @visibleForTesting this.beforeReadCachedFile,
  }) : cacheDirectory = Directory(path.join(configDir, 'image_cache')),
       _publicHttpClient =
           publicHttpClient ??
           PublicHttpClient(
             httpsOnly: true,
             maxRedirects: 0,
             exactHostOnly: true,
             maxResponseBytes: maxImageBytes,
             timeout: const Duration(seconds: 20),
           ),
       _ownsPublicClient = publicHttpClient == null,
       redactor = redactor ?? SecretRedactor(),
       _logger = logger ?? Logger('uniseerr.cover_store') {
    _loadIndexSync();
  }

  static const Set<ServiceInstanceKind> _allowedInstanceKinds =
      <ServiceInstanceKind>{
        ServiceInstanceKind.inkarr,
        ServiceInstanceKind.phonarr,
        ServiceInstanceKind.jellyfin,
        ServiceInstanceKind.komga,
      };

  static final RegExp _tokenPattern = RegExp(r'^[0-9a-f]{64}$');
  static final Random _random = Random.secure();

  final Directory cacheDirectory;
  final UniseerrDatabase database;
  final IntegrationService integrationService;
  final http.Client _publicHttpClient;
  final bool _ownsPublicClient;
  final http.Client? _internalHttpClient;
  final FutureOr<Set<String>> Function()? _allowedCoverHostsProvider;
  final SecretRedactor redactor;
  final Logger _logger;
  final int maxImageBytes;
  final int maxTokens;
  final Duration indexSaveDebounce;
  @visibleForTesting
  final FutureOr<void> Function(File file)? beforeReadCachedFile;

  final Map<String, _CoverMetadata> _byToken = <String, _CoverMetadata>{};
  final Map<String, String> _tokenByCanonicalKey = <String, String>{};
  final Map<String, Set<String>> _tokensByCanonicalKey =
      <String, Set<String>>{};
  final Map<String, Future<Uint8List>> _inFlightDownloads =
      <String, Future<Uint8List>>{};
  Timer? _saveTimer;
  Future<void>? _activeSave;
  bool _indexDirty = false;
  bool _isClosed = false;

  File get _indexFile => File(path.join(cacheDirectory.path, 'index.json'));

  /// Registers a remote cover URL or fulfillment cover reference and returns
  /// its opaque `/api/v1/covers/token/<64-hex>` URL.
  ///
  /// Adult classification ratchets monotonically so an adult token can never
  /// be downgraded to SFW.
  String registerCover({
    required CanonicalMediaId mediaId,
    required bool isAdult,
    String? remoteUrl,
    String? instanceId,
    String? fulfillmentCoverRef,
  }) {
    final descriptor = instanceId != null
        ? '$instanceId|${fulfillmentCoverRef ?? remoteUrl ?? ''}'
        : (remoteUrl ?? '');
    if (descriptor.trim().isEmpty) {
      return '/api/v1/covers/${Uri.encodeComponent(mediaId.mediaType.wireValue)}'
          '/${Uri.encodeComponent(mediaId.providerId)}'
          '/${Uri.encodeComponent(mediaId.externalId)}';
    }
    final token = sha256Hex('${mediaId.key}|$descriptor');
    final existing = _byToken[token];
    final nextMetadata = existing != null
        ? existing.withRatchetedAdult(isAdult)
        : _CoverMetadata(
            token: token,
            canonicalKey: mediaId.key,
            isAdult: isAdult,
            remoteUrl: remoteUrl?.trim(),
            instanceId: instanceId?.trim(),
            fulfillmentCoverRef: fulfillmentCoverRef?.trim(),
          );
    _putToken(nextMetadata);
    if (isAdult) {
      database.ratchetLibraryItemAdult(mediaId);
    }
    _scheduleIndexSave();
    return '/api/v1/covers/token/$token';
  }

  static const String _tokenUrlPrefix = '/api/v1/covers/token/';

  /// Extracts a cover token from a `/api/v1/covers/token/<token>` URL.
  static String? extractTokenFromUrl(String? coverUrl) {
    if (coverUrl == null || !coverUrl.startsWith(_tokenUrlPrefix)) {
      return null;
    }
    return coverUrl.substring(_tokenUrlPrefix.length);
  }

  /// Returns `true` if [coverUrl] references an adult cover token or an adult
  /// canonical `/api/v1/covers/<mediaType>/<providerId>/<externalId>` item.
  bool isCoverUrlAdult(String? coverUrl) {
    if (coverUrl == null || coverUrl.isEmpty) {
      return false;
    }
    final parsed = Uri.tryParse(coverUrl);
    if (parsed == null ||
        parsed.hasScheme ||
        parsed.hasAuthority ||
        !parsed.path.startsWith('/')) {
      return false;
    }
    final List<String> rawSegments;
    try {
      rawSegments = parsed.normalizePath().pathSegments;
    } on FormatException {
      return false;
    } on ArgumentError {
      return false;
    }
    final segments = <String>[];
    for (final segment in rawSegments) {
      if (segment.isEmpty || segment == '.') {
        continue;
      }
      if (segment == '..') {
        if (segments.isNotEmpty) {
          segments.removeLast();
        }
        continue;
      }
      segments.add(segment);
    }
    if (segments.length == 5 &&
        segments[0] == 'api' &&
        segments[1] == 'v1' &&
        segments[2] == 'covers' &&
        segments[3] == 'token') {
      return isTokenAdult(segments[4]);
    }
    if (segments.length < 6 ||
        segments[0] != 'api' ||
        segments[1] != 'v1' ||
        segments[2] != 'covers') {
      return false;
    }
    final mediaType = MediaType.tryParse(segments[3]);
    final providerId = segments[4].trim().toLowerCase();
    final externalId = segments.sublist(5).join('/').trim();
    if (mediaType == null || providerId.isEmpty || externalId.isEmpty) {
      return false;
    }
    return isCanonicalMediaAdult(
      CanonicalMediaId(
        mediaType: mediaType,
        providerId: providerId,
        externalId: externalId,
      ),
    );
  }

  /// Returns `true` if [mediaId] is marked adult in `library_items`,
  /// `media_requests`, or any registered cover entry.
  bool isCanonicalMediaAdult(CanonicalMediaId mediaId) =>
      (database.getLibraryItem(mediaId)?.isAdult ?? false) ||
      _hasAdultRequest(mediaId) ||
      isMediaAdult(mediaId);

  /// Permanently marks every stored cover token matching [mediaId] as adult
  /// without disturbing LRU order.
  void ratchetCanonicalMediaAdult(CanonicalMediaId mediaId) {
    database.ratchetLibraryItemAdult(mediaId);
    final tokens = _tokensByCanonicalKey[mediaId.key];
    if (tokens == null || tokens.isEmpty) {
      return;
    }
    var changed = false;
    for (final token in tokens) {
      final metadata = _byToken[token];
      if (metadata == null || metadata.isAdult) {
        continue;
      }
      _byToken[token] = metadata.withRatchetedAdult(true);
      changed = true;
    }
    if (changed) {
      _scheduleIndexSave();
    }
  }

  /// Permanently marks every stored cover token associated with [instanceId]
  /// as adult without disturbing LRU order.
  void ratchetInstanceAdult(String instanceId) {
    if (instanceId.isEmpty) {
      return;
    }
    var changed = false;
    for (final entry in _byToken.entries.toList(growable: false)) {
      final metadata = entry.value;
      if (metadata.instanceId != instanceId || metadata.isAdult) {
        continue;
      }
      _byToken[entry.key] = metadata.withRatchetedAdult(true);
      changed = true;
    }
    if (changed) {
      _scheduleIndexSave();
    }
  }

  /// Returns `true` if [token] maps to adult content, an instance currently
  /// marked as adult, or canonical media marked adult locally.
  bool isTokenAdult(String token) {
    final normalized = token.trim().toLowerCase();
    if (!_tokenPattern.hasMatch(normalized)) {
      return false;
    }
    final metadata = _byToken[normalized];
    if (metadata == null) {
      return false;
    }
    if (_isMetadataDirectlyAdult(metadata)) {
      return true;
    }
    final mediaId = CanonicalMediaId.tryParse(metadata.canonicalKey);
    if (mediaId != null && isCanonicalMediaAdult(mediaId)) {
      return true;
    }
    return false;
  }

  /// Returns `true` if any stored cover entry for [mediaId] is marked adult or
  /// belongs to an instance currently marked as adult.
  bool isMediaAdult(CanonicalMediaId mediaId) {
    final tokens = _tokensByCanonicalKey[mediaId.key];
    if (tokens == null || tokens.isEmpty) {
      return false;
    }
    for (final token in tokens) {
      final metadata = _byToken[token];
      if (metadata != null && _isMetadataDirectlyAdult(metadata)) {
        return true;
      }
    }
    return false;
  }

  bool _isMetadataDirectlyAdult(_CoverMetadata metadata) {
    if (metadata.isAdult) {
      return true;
    }
    final instanceId = metadata.instanceId;
    if (instanceId != null && instanceId.isNotEmpty) {
      return database.getInstanceById(instanceId)?.isAdult ?? false;
    }
    return false;
  }

  /// Stores pre-validated raster image bytes directly under an opaque token
  /// (useful for tests or trusted uploads).
  Future<String> storeCoverBytes({
    required CanonicalMediaId mediaId,
    required bool isAdult,
    required Uint8List bytes,
  }) async {
    final mimeType = detectRasterImage(bytes)?.mimeType;
    if (mimeType == null) {
      throw const ValidationError('Cover bytes must be a valid raster image.');
    }
    final token = sha256Hex('${mediaId.key}|inline');
    final existing = _byToken[token];
    final metadata = existing != null
        ? existing.withRatchetedAdult(isAdult, contentType: mimeType)
        : _CoverMetadata(
            token: token,
            canonicalKey: mediaId.key,
            isAdult: isAdult,
            contentType: mimeType,
          );
    await _writeCachedBytes(token, bytes);
    _putToken(metadata);
    if (isAdult) {
      database.ratchetLibraryItemAdult(mediaId);
    }
    _scheduleIndexSave();
    return token;
  }

  /// Serves a cached or freshly fetched cover strictly enforcing [AdultPolicy]
  /// BEFORE fetching or returning bytes.
  Future<ServedCover> fetchByToken({
    required String token,
    required bool serverAllowAdult,
    required bool userAllowAdult,
  }) async {
    final normalized = token.trim().toLowerCase();
    if (!_tokenPattern.hasMatch(normalized)) {
      throw const NotFoundError('Cover token not found.');
    }
    final metadata = _byToken[normalized];
    if (metadata == null) {
      throw const NotFoundError('Cover token not found.');
    }
    final mediaId = CanonicalMediaId.tryParse(metadata.canonicalKey);
    final effectiveIsAdult =
        _isMetadataDirectlyAdult(metadata) ||
        (mediaId != null && isCanonicalMediaAdult(mediaId));
    var activeMetadata = metadata;
    if (effectiveIsAdult) {
      if (mediaId != null) {
        ratchetCanonicalMediaAdult(mediaId);
        activeMetadata = _byToken[normalized] ?? metadata;
      } else if (!metadata.isAdult) {
        // Ratchet in place so a denied 403 probe cannot bump LRU position.
        activeMetadata = metadata.withRatchetedAdult(true);
        _byToken[normalized] = activeMetadata;
        _tokenByCanonicalKey[activeMetadata.canonicalKey] = normalized;
        _scheduleIndexSave();
      }
    }
    if (!AdultPolicy.canView(
      isAdult: effectiveIsAdult,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    )) {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }
    _touchToken(normalized, activeMetadata);

    final cachedFile = _cacheFileForToken(normalized);
    try {
      if (await cachedFile.exists()) {
        await beforeReadCachedFile?.call(cachedFile);
        final cachedBytes = await cachedFile.readAsBytes();
        final mimeType = detectRasterImage(cachedBytes)?.mimeType;
        if (mimeType != null) {
          final latestMetadata = _byToken[normalized] ?? activeMetadata;
          final latestMediaId =
              CanonicalMediaId.tryParse(latestMetadata.canonicalKey) ?? mediaId;
          final postReadIsAdult =
              effectiveIsAdult ||
              _isMetadataDirectlyAdult(latestMetadata) ||
              (latestMediaId != null && isCanonicalMediaAdult(latestMediaId));
          if (postReadIsAdult) {
            if (latestMediaId != null) {
              ratchetCanonicalMediaAdult(latestMediaId);
            } else if (!latestMetadata.isAdult) {
              _byToken[normalized] = latestMetadata.withRatchetedAdult(true);
              _tokenByCanonicalKey[latestMetadata.canonicalKey] = normalized;
              _scheduleIndexSave();
            }
          }
          if (!AdultPolicy.canView(
            isAdult: postReadIsAdult,
            serverAllowAdult: serverAllowAdult,
            userAllowAdult: userAllowAdult,
          )) {
            throw const ForbiddenError(
              'Adult content is disabled for this account.',
              code: 'adult_policy_denied',
            );
          }
          return ServedCover(bytes: cachedBytes, contentType: mimeType);
        }
        await cachedFile.delete();
      }
    } on PathNotFoundException {
      // Async LRU eviction deleted the file mid-read; fall through to re-fetch.
    }

    final existingDownload = _inFlightDownloads[normalized];
    final Uint8List downloaded;
    if (existingDownload != null) {
      downloaded = await existingDownload;
    } else {
      final future = _downloadCoverBytes(metadata);
      _inFlightDownloads[normalized] = future;
      try {
        downloaded = await future;
      } finally {
        if (identical(_inFlightDownloads[normalized], future)) {
          unawaited(_inFlightDownloads.remove(normalized));
        }
      }
    }
    final mimeType = detectRasterImage(downloaded)?.mimeType;
    if (mimeType == null) {
      throw const UpstreamError('Upstream cover is not a valid raster image.');
    }
    if (existingDownload == null) {
      await _writeCachedBytes(normalized, downloaded);
    }
    final latestMetadata = _byToken[normalized] ?? activeMetadata;
    final latestMediaId =
        CanonicalMediaId.tryParse(latestMetadata.canonicalKey) ?? mediaId;
    final postFetchIsAdult =
        effectiveIsAdult ||
        _isMetadataDirectlyAdult(latestMetadata) ||
        (latestMediaId != null && isCanonicalMediaAdult(latestMediaId));
    if (postFetchIsAdult) {
      if (latestMediaId != null) {
        ratchetCanonicalMediaAdult(latestMediaId);
      }
    }
    _putToken(
      latestMetadata.withRatchetedAdult(
        postFetchIsAdult,
        contentType: mimeType,
      ),
    );
    _scheduleIndexSave();
    if (!AdultPolicy.canView(
      isAdult: postFetchIsAdult,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    )) {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }
    return ServedCover(bytes: downloaded, contentType: mimeType);
  }

  /// Resolves and serves a cover by canonical `(mediaType, providerId, externalId)`.
  Future<ServedCover> fetchByCanonicalId({
    required CanonicalMediaId mediaId,
    required bool serverAllowAdult,
    required bool userAllowAdult,
  }) async {
    final knownAdult = isCanonicalMediaAdult(mediaId);
    if (knownAdult) {
      ratchetCanonicalMediaAdult(mediaId);
    }
    if (!AdultPolicy.canView(
      isAdult: knownAdult,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    )) {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }

    final token = _tokenByCanonicalKey[mediaId.key];
    if (token != null) {
      return fetchByToken(
        token: token,
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: userAllowAdult,
      );
    }

    throw const NotFoundError('No cover image is registered for this item.');
  }

  void close() {
    _isClosed = true;
    _saveTimer?.cancel();
    _saveTimer = null;
    if (_indexDirty) {
      try {
        _saveIndexSync();
        _indexDirty = false;
      } on Object catch (error) {
        _logger.warning(
          'Failed to flush cover cache index during shutdown: '
          '${redactor.redactString(error.toString())}',
        );
      }
    }
    if (_ownsPublicClient) {
      _publicHttpClient.close();
    }
  }

  Future<Uint8List> _downloadCoverBytes(_CoverMetadata metadata) async {
    final instanceId = metadata.instanceId;
    if (instanceId != null && instanceId.isNotEmpty) {
      final instance = database.getInstanceById(instanceId);
      if (instance == null ||
          !instance.enabled ||
          !_allowedInstanceKinds.contains(instance.kind)) {
        throw const ForbiddenError(
          'Cover origin instance is not configured or not allowed.',
        );
      }
      if ((instance.kind == ServiceInstanceKind.inkarr ||
              instance.kind == ServiceInstanceKind.phonarr) &&
          metadata.fulfillmentCoverRef != null &&
          metadata.fulfillmentCoverRef!.isNotEmpty) {
        final client = integrationService.createFulfillmentClient(instance);
        try {
          final bytes = await client.fetchCoverBytes(
            metadata.fulfillmentCoverRef!,
          );
          if (bytes.length > maxImageBytes) {
            throw const UpstreamError('Cover image exceeds size limit.');
          }
          return bytes;
        } finally {
          client.close();
        }
      }
      final remoteUrl = metadata.remoteUrl;
      if (remoteUrl == null || remoteUrl.isEmpty) {
        throw const NotFoundError('Cover reference is missing.');
      }
      final instanceOrigin = normalizeOrigin(instance.baseUrl);
      final targetOrigin = normalizeOrigin(remoteUrl);
      if (instanceOrigin == null ||
          targetOrigin == null ||
          targetOrigin != instanceOrigin) {
        throw const ForbiddenError(
          'Cover URL does not match configured instance origin.',
        );
      }
      final client = ServiceHttpClient(
        baseUrl: instance.baseUrl,
        serviceName: instance.name,
        httpClient: _internalHttpClient,
        redactor: redactor,
        maxResponseBytes: maxImageBytes,
      );
      try {
        final request = http.Request('GET', Uri.parse(remoteUrl));
        final apiKey = instance.apiKey;
        if (apiKey != null && apiKey.isNotEmpty) {
          if (instance.kind == ServiceInstanceKind.jellyfin) {
            request.headers['x-emby-token'] = apiKey;
          } else if (instance.kind == ServiceInstanceKind.komga ||
              instance.kind == ServiceInstanceKind.inkarr ||
              instance.kind == ServiceInstanceKind.phonarr) {
            request.headers['x-api-key'] = apiKey;
          }
        }
        final response = await client.send(request);
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw client.mapHttpError(response.statusCode, response.body);
        }
        if (response.bodyBytes.length > maxImageBytes) {
          throw const UpstreamError('Cover image exceeds size limit.');
        }
        return response.bodyBytes;
      } finally {
        client.close();
      }
    }

    final remoteUrl = metadata.remoteUrl;
    if (remoteUrl == null || remoteUrl.isEmpty) {
      throw const NotFoundError('Cover source URL is missing.');
    }
    final validated = validateStrictPublicHttpUrl(remoteUrl, httpsOnly: true);
    final allowedHosts =
        await (_allowedCoverHostsProvider?.call() ??
            ProviderExtension.coverHosts());
    final normalizedAllowed = <String>{
      for (final host in allowedHosts) host.toLowerCase(),
    };
    if (validated == null ||
        !normalizedAllowed.contains(validated.host.toLowerCase())) {
      throw const ForbiddenError(
        'Cover host is not in the allowed official CDN list.',
      );
    }
    final http.Response response;
    try {
      final request = http.Request('GET', validated);
      final streamed = await _publicHttpClient.send(request);
      response = await http.Response.fromStream(streamed);
    } on DomainError {
      rethrow;
    } catch (error) {
      throw UpstreamError(
        'Cover download failed: ${redactor.redactString(error.toString())}',
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw UpstreamError('Cover CDN returned HTTP ${response.statusCode}.');
    }
    if (response.bodyBytes.length > maxImageBytes) {
      throw const UpstreamError('Cover image exceeds size limit.');
    }
    return response.bodyBytes;
  }

  bool _hasAdultRequest(CanonicalMediaId mediaId) =>
      database.hasAdultRequestForMedia(mediaId);

  void _touchToken(String token, _CoverMetadata metadata) {
    _byToken.remove(token);
    _byToken[token] = metadata;
  }

  void _putToken(_CoverMetadata metadata) {
    final existing = _byToken[metadata.token];
    final merged = existing != null
        ? metadata.withRatchetedAdult(existing.isAdult)
        : metadata;
    _byToken.remove(merged.token);
    _byToken[merged.token] = merged;
    _tokensByCanonicalKey
        .putIfAbsent(merged.canonicalKey, () => <String>{})
        .add(merged.token);
    final previousForCanonical = _tokenByCanonicalKey[merged.canonicalKey];
    if (previousForCanonical == null ||
        _byToken[previousForCanonical]?.isAdult != true ||
        merged.isAdult) {
      _tokenByCanonicalKey[merged.canonicalKey] = merged.token;
    }
    while (_byToken.length > maxTokens) {
      final oldestToken = _byToken.keys.first;
      final evicted = _byToken.remove(oldestToken);
      if (evicted != null) {
        final keyTokens = _tokensByCanonicalKey[evicted.canonicalKey];
        if (keyTokens != null) {
          keyTokens.remove(oldestToken);
          if (keyTokens.isEmpty) {
            _tokensByCanonicalKey.remove(evicted.canonicalKey);
          }
        }
        if (_tokenByCanonicalKey[evicted.canonicalKey] == oldestToken) {
          if (keyTokens != null && keyTokens.isNotEmpty) {
            _tokenByCanonicalKey[evicted.canonicalKey] = keyTokens.first;
          } else {
            _tokenByCanonicalKey.remove(evicted.canonicalKey);
          }
        }
        unawaited(_deleteCachedFileQuietly(oldestToken));
      }
    }
  }

  Future<void> _deleteCachedFileQuietly(String token) async {
    try {
      final file = _cacheFileForToken(token);
      if (await file.exists()) {
        await file.delete();
      }
    } on FileSystemException {
      // Best-effort cleanup of evicted cache bytes.
    }
  }

  File _cacheFileForToken(String token) =>
      File(path.join(cacheDirectory.path, '$token.bin'));

  Future<void> _writeCachedBytes(String token, Uint8List bytes) async {
    if (!await cacheDirectory.exists()) {
      await cacheDirectory.create(recursive: true);
    }
    final target = _cacheFileForToken(token);
    final temp = File('${target.path}.${_randomHex()}.tmp');
    try {
      await temp.writeAsBytes(bytes, flush: true);
      await temp.rename(target.path);
    } on Object {
      if (await temp.exists()) {
        await temp.delete();
      }
      rethrow;
    }
  }

  void _loadIndexSync() {
    if (!_indexFile.existsSync()) {
      return;
    }
    try {
      final decoded = jsonDecode(_indexFile.readAsStringSync());
      if (decoded is! Map) {
        return;
      }
      for (final entry in decoded.entries) {
        if (entry.key is! String || entry.value is! Map) {
          continue;
        }
        final metadata = _CoverMetadata.fromJson(
          Map<String, Object?>.from(entry.value as Map),
        );
        final existing = _byToken[metadata.token];
        final merged = existing != null
            ? existing.withRatchetedAdult(
                metadata.isAdult,
                contentType: metadata.contentType,
              )
            : metadata;
        _putToken(merged);
      }
    } on Object catch (error) {
      _logger.warning(
        'Ignoring unreadable cover cache index; rebuilding on demand: '
        '${redactor.redactString(error.toString())}',
      );
    }
  }

  void _scheduleIndexSave() {
    _indexDirty = true;
    if (_isClosed || _saveTimer != null) {
      return;
    }
    _saveTimer = Timer(indexSaveDebounce, () {
      _saveTimer = null;
      unawaited(_flushIndexAsync());
    });
  }

  Future<void> _flushIndexAsync() async {
    if (_isClosed || !_indexDirty) {
      return;
    }
    if (_activeSave != null) {
      _scheduleIndexSave();
      return;
    }
    _indexDirty = false;
    final encoded = _encodeIndexJson();
    final future = _writeIndexFileAsync(encoded);
    _activeSave = future;
    try {
      await future;
    } on Object {
      if (!_isClosed) {
        _indexDirty = true;
        _scheduleIndexSave();
      }
    } finally {
      if (identical(_activeSave, future)) {
        _activeSave = null;
      }
      if (!_isClosed && _indexDirty) {
        _scheduleIndexSave();
      }
    }
  }

  Future<void> _writeIndexFileAsync(String encoded) async {
    if (_isClosed) {
      return;
    }
    if (!await cacheDirectory.exists()) {
      await cacheDirectory.create(recursive: true);
    }
    final temp = File('${_indexFile.path}.${_randomHex()}.tmp');
    try {
      await temp.writeAsString(encoded, flush: true);
      await temp.rename(_indexFile.path);
    } on Object {
      if (await temp.exists()) {
        await temp.delete();
      }
      rethrow;
    }
  }

  String _encodeIndexJson() => jsonEncode(<String, Object?>{
    for (final entry in _byToken.entries) entry.key: entry.value.toJson(),
  });

  void _saveIndexSync() {
    if (!cacheDirectory.existsSync()) {
      cacheDirectory.createSync(recursive: true);
    }
    final temp = File('${_indexFile.path}.${_randomHex()}.tmp');
    try {
      temp.writeAsStringSync(_encodeIndexJson(), flush: true);
      temp.renameSync(_indexFile.path);
    } on Object {
      if (temp.existsSync()) {
        temp.deleteSync();
      }
      rethrow;
    }
  }

  static String _randomHex([int byteCount = 8]) {
    return List<String>.generate(
      byteCount,
      (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }
}
