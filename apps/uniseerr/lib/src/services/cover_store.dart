import 'dart:async';
import 'dart:io';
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
import 'cover_index_store.dart';

/// Cached raster image response returned by [CoverStore].
@immutable
final class ServedCover {
  const ServedCover({required this.bytes, required this.contentType});

  final Uint8List bytes;
  final String contentType;
}

/// Opaque 64-hex token cover proxy and disk cache under
/// `<CONFIG_DIR>/image_cache/`.
///
/// Restricts outbound fetches strictly to official clean CDNs declared by
/// installed metadata extensions or configured `jellyfin`/`komga`/`shoko`
/// Media Server origins, verifies raster magic bytes with [detectRasterImage],
/// and enforces [AdultPolicy] BEFORE fetching or returning image bytes.
class CoverStore {
  static const int defaultMaxImageBytes = 10 * 1024 * 1024;

  CoverStore({
    required String configDir,
    required this.database,
    http.Client? publicHttpClient,
    this._internalHttpClient,
    this._allowedCoverHostsProvider,
    SecretRedactor? redactor,
    Logger? logger,
    this.maxImageBytes = defaultMaxImageBytes,
    this.maxTokens = 10000,
    this.indexSaveDebounce = const Duration(milliseconds: 250),
    @visibleForTesting this.beforeReadCachedFile,
    @visibleForTesting
    FutureOr<void> Function(File tempFile)? beforeRenameIndexFile,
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
    _index = CoverIndexStore(
      cacheDirectory: cacheDirectory,
      maxTokens: maxTokens,
      indexSaveDebounce: indexSaveDebounce,
      redactor: this.redactor,
      logger: _logger,
      onEvictToken: (token) => unawaited(_deleteCachedFileQuietly(token)),
      beforeRenameIndexFile: beforeRenameIndexFile,
    );
  }

  static const Set<ServiceInstanceKind> _allowedInstanceKinds =
      <ServiceInstanceKind>{
        ServiceInstanceKind.jellyfin,
        ServiceInstanceKind.komga,
        ServiceInstanceKind.shoko,
      };

  static const String _tokenUrlPrefix = '/api/v1/covers/token/';
  static final RegExp _tokenPattern = RegExp(r'^[0-9a-f]{64}$');

  final Directory cacheDirectory;
  final UniseerrDatabase database;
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

  late final CoverIndexStore _index;
  final Map<String, Future<Uint8List>> _inFlightDownloads =
      <String, Future<Uint8List>>{};

  @visibleForTesting
  Future<void>? get pendingIndexSave => _index.pendingIndexSave;

  /// Registers a remote cover URL or Media Server cover URL and returns its
  /// opaque `/api/v1/covers/token/<64-hex>` URL.
  ///
  /// Adult classification ratchets monotonically so an adult token can never
  /// be downgraded to SFW. When [skipLibraryRatchet] is `true`, callers that
  /// already verified library state avoid redundant SQLite lookups/writes.
  String registerCover({
    required CanonicalMediaId mediaId,
    required bool isAdult,
    String? remoteUrl,
    String? instanceId,
    bool skipLibraryRatchet = false,
  }) {
    final descriptor = instanceId != null
        ? '$instanceId|${remoteUrl ?? ''}'
        : (remoteUrl ?? '');
    if (descriptor.trim().isEmpty) {
      return '/api/v1/covers/${Uri.encodeComponent(mediaId.mediaType.wireValue)}'
          '/${Uri.encodeComponent(mediaId.providerId)}'
          '/${Uri.encodeComponent(mediaId.externalId)}';
    }
    final token = sha256Hex('${mediaId.key}|$descriptor');
    final existing = _index[token];
    final nextMetadata = existing != null
        ? existing.withRatchetedAdult(isAdult)
        : CoverMetadata(
            token: token,
            canonicalKey: mediaId.key,
            isAdult: isAdult,
            remoteUrl: remoteUrl?.trim(),
            instanceId: instanceId?.trim(),
          );
    final metadataChanged = _index.put(nextMetadata);
    if (isAdult &&
        !skipLibraryRatchet &&
        database.library.getLibraryItem(mediaId)?.isAdult == false) {
      database.library.ratchetLibraryItemAdult(mediaId);
    }
    if (metadataChanged) {
      _index.scheduleSave();
    }
    return '$_tokenUrlPrefix$token';
  }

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
      (database.library.getLibraryItem(mediaId)?.isAdult ?? false) ||
      database.requests.hasAdultRequestForMedia(mediaId) ||
      isMediaAdult(mediaId);

  /// Permanently marks every stored cover token matching [mediaId] as adult
  /// without disturbing LRU order.
  void ratchetCanonicalMediaAdult(CanonicalMediaId mediaId) {
    database.library.ratchetLibraryItemAdult(mediaId);
    _index.ratchetCanonicalKeyAdult(mediaId.key);
  }

  /// Permanently marks every stored cover token associated with [instanceId]
  /// as adult without disturbing LRU order.
  void ratchetInstanceAdult(String instanceId) {
    _index.ratchetInstanceAdult(instanceId);
  }

  /// Returns `true` if [token] maps to adult content, an instance currently
  /// marked as adult, or canonical media marked adult locally.
  bool isTokenAdult(
    String token, {
    Map<String, ServiceInstanceRecord>? instancesById,
    bool skipCanonicalDbCheck = false,
  }) {
    final normalized = token.trim().toLowerCase();
    if (!_tokenPattern.hasMatch(normalized)) {
      return false;
    }
    final metadata = _index[normalized];
    if (metadata == null) {
      return false;
    }
    if (_isMetadataDirectlyAdult(metadata, instancesById: instancesById)) {
      return true;
    }
    if (skipCanonicalDbCheck) {
      return false;
    }
    final mediaId = CanonicalMediaId.tryParse(metadata.canonicalKey);
    return mediaId != null && isCanonicalMediaAdult(mediaId);
  }

  /// Returns `true` if any stored cover entry for [mediaId] is marked adult or
  /// belongs to an instance currently marked as adult.
  bool isMediaAdult(
    CanonicalMediaId mediaId, {
    Map<String, ServiceInstanceRecord>? instancesById,
  }) {
    final tokens = _index.tokensForCanonicalKey(mediaId.key);
    if (tokens == null || tokens.isEmpty) {
      return false;
    }
    for (final token in tokens) {
      final metadata = _index[token];
      if (metadata != null &&
          _isMetadataDirectlyAdult(metadata, instancesById: instancesById)) {
        return true;
      }
    }
    return false;
  }

  /// Collects any `instanceId` referenced by cover tokens registered for
  /// [mediaIds] so callers can batch-load instances in a single SQLite query.
  Set<String> instanceIdsForMediaIds(Iterable<CanonicalMediaId> mediaIds) {
    final result = <String>{};
    for (final mediaId in mediaIds) {
      final tokens = _index.tokensForCanonicalKey(mediaId.key);
      if (tokens == null) {
        continue;
      }
      for (final token in tokens) {
        final instanceId = _index[token]?.instanceId;
        if (instanceId != null && instanceId.isNotEmpty) {
          result.add(instanceId);
        }
      }
    }
    return result;
  }

  bool _isMetadataDirectlyAdult(
    CoverMetadata metadata, {
    Map<String, ServiceInstanceRecord>? instancesById,
  }) {
    if (metadata.isAdult) {
      return true;
    }
    final instanceId = metadata.instanceId;
    if (instanceId != null && instanceId.isNotEmpty) {
      final instance = instancesById != null
          ? instancesById[instanceId]
          : database.instances.getInstanceById(instanceId);
      return instance?.isAdult ?? false;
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
    final existing = _index[token];
    final metadata = existing != null
        ? existing.withRatchetedAdult(isAdult, contentType: mimeType)
        : CoverMetadata(
            token: token,
            canonicalKey: mediaId.key,
            isAdult: isAdult,
            contentType: mimeType,
          );
    await _writeCachedBytes(token, bytes);
    _index.put(metadata);
    if (isAdult) {
      database.library.ratchetLibraryItemAdult(mediaId);
    }
    _index.scheduleSave();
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
    final metadata = _index[normalized];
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
        activeMetadata = _index[normalized] ?? metadata;
      } else if (!metadata.isAdult) {
        // Ratchet in place so a denied 403 probe cannot bump LRU position.
        activeMetadata = metadata.withRatchetedAdult(true);
        _index.replaceInPlace(activeMetadata);
        _index.scheduleSave();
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
    _index.touch(normalized, activeMetadata);

    final cachedFile = _cacheFileForToken(normalized);
    try {
      if (await cachedFile.exists()) {
        await beforeReadCachedFile?.call(cachedFile);
        final cachedBytes = await cachedFile.readAsBytes();
        final mimeType = detectRasterImage(cachedBytes)?.mimeType;
        if (mimeType != null) {
          final latestMetadata = _index[normalized] ?? activeMetadata;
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
              _index.replaceInPlace(latestMetadata.withRatchetedAdult(true));
              _index.scheduleSave();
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
    final latestMetadata = _index[normalized] ?? activeMetadata;
    final latestMediaId =
        CanonicalMediaId.tryParse(latestMetadata.canonicalKey) ?? mediaId;
    final postFetchIsAdult =
        effectiveIsAdult ||
        _isMetadataDirectlyAdult(latestMetadata) ||
        (latestMediaId != null && isCanonicalMediaAdult(latestMediaId));
    if (postFetchIsAdult && latestMediaId != null) {
      ratchetCanonicalMediaAdult(latestMediaId);
    }
    _index.put(
      latestMetadata.withRatchetedAdult(
        postFetchIsAdult,
        contentType: mimeType,
      ),
    );
    _index.scheduleSave();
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

    final token = _index.tokenForCanonicalKey(mediaId.key);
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
    _index.close();
    if (_ownsPublicClient) {
      _publicHttpClient.close();
    }
  }

  Future<Uint8List> _downloadCoverBytes(CoverMetadata metadata) async {
    final instanceId = metadata.instanceId;
    if (instanceId != null && instanceId.isNotEmpty) {
      final instance = database.instances.getInstanceById(instanceId);
      if (instance == null ||
          !instance.enabled ||
          !_allowedInstanceKinds.contains(instance.kind)) {
        throw const ForbiddenError(
          'Cover origin instance is not configured or not allowed.',
        );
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
          } else if (instance.kind == ServiceInstanceKind.komga) {
            request.headers['x-api-key'] = apiKey;
          } else if (instance.kind == ServiceInstanceKind.shoko) {
            request.headers['apikey'] = apiKey;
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
    await atomicWriteFile(_cacheFileForToken(token), bytes);
  }
}
