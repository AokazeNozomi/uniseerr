import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import '../../errors/domain_errors.dart';
import '../../files/image_magic.dart';
import '../../files/path_safety.dart';
import '../../fulfillment/runner_rpc_models.dart';
import '../../security/constant_time.dart';
import '../../security/public_http_client.dart';
import '../../security/secret_redactor.dart';
import '../../security/url_policy.dart';
import '../../storage/ttl_cache.dart';

/// Callback fetching media bytes through an isolated runner sidecar.
typedef RunnerMediaFetchCallback = Future<Uint8List> Function(
  RunnerFetchMediaRequest request,
);

@immutable
final class _CoverSourceDescriptor {
  const _CoverSourceDescriptor({
    required this.url,
    required this.allowedHosts,
    required this.jpProxyPolicy,
    required this.useRunner,
  });

  final String url;
  final List<String> allowedHosts;
  final JpProxyPolicy jpProxyPolicy;
  final bool useRunner;
}

/// Cached raster cover image response.
@immutable
final class CachedCoverImage {
  const CachedCoverImage({required this.bytes, required this.contentType});

  final Uint8List bytes;
  final String contentType;
}

/// Maps opaque 64-hex SHA-256 cover tokens to magic-byte-verified raster
/// images cached under `<CONFIG_DIR>/covers`.
///
/// Never accepts raw upstream URLs in [fetchCover], eliminating open SSRF proxy
/// surfaces on the catalog cover endpoint.
final class CoverCacheService {
  CoverCacheService({
    required this.coversDirectory,
    required this.fetchRunnerMedia,
    this.directCoverHostsResolver,
    http.Client? publicHttpClient,
    SecretRedactor? redactor,
    this.maxCoverBytes = 10 * 1024 * 1024,
  }) : _publicHttpClient =
           publicHttpClient ??
           PublicHttpClient(
             httpsOnly: true,
             maxRedirects: 0,
             maxResponseBytes: maxCoverBytes,
           ),
       _redactor = redactor ?? SecretRedactor(),
       _ownsHttpClient = publicHttpClient == null;

  static final RegExp _tokenPattern = RegExp(r'^[0-9a-f]{64}$');
  static const List<String> _cachedExtensions = <String>[
    '.jpg',
    '.png',
    '.webp',
    '.gif',
    '.bmp',
  ];

  final Directory coversDirectory;
  final RunnerMediaFetchCallback fetchRunnerMedia;
  final Future<Set<String>> Function()? directCoverHostsResolver;
  final http.Client _publicHttpClient;
  final SecretRedactor _redactor;
  final bool _ownsHttpClient;
  final int maxCoverBytes;

  final TtlCache<String, _CoverSourceDescriptor> _descriptors =
      TtlCache<String, _CoverSourceDescriptor>(
        maxEntries: 5000,
        defaultTtl: const Duration(hours: 6),
      );
  final Map<String, Future<CachedCoverImage?>> _inFlightComputes =
      <String, Future<CachedCoverImage?>>{};

  /// Registers an upstream cover URL and returns an opaque 64-hex token.
  String registerCover({
    required String providerId,
    required String url,
    List<String> allowedHosts = const <String>[],
    JpProxyPolicy jpProxyPolicy = JpProxyPolicy.never,
    bool useRunner = false,
  }) {
    final token = sha256Hex('$providerId|$url');
    _descriptors.set(
      token,
      _CoverSourceDescriptor(
        url: url,
        allowedHosts: List<String>.unmodifiable(allowedHosts),
        jpProxyPolicy: jpProxyPolicy,
        useRunner: useRunner,
      ),
    );
    return token;
  }

  /// Returns a previously disk-cached cover for an opaque 64-hex [token], or
  /// `null` when absent.
  Future<CachedCoverImage?> readCachedCover(String token) async {
    final normalizedToken = _validateToken(token);
    return _readFromDisk(normalizedToken);
  }

  /// Validates raster magic bytes and atomically writes [bytes] to the disk
  /// cache under the opaque 64-hex [token].
  Future<CachedCoverImage> storeCachedCover(
    String token,
    Uint8List bytes,
  ) async {
    final normalizedToken = _validateToken(token);
    if (bytes.length > maxCoverBytes) {
      throw const UpstreamError('Cover image exceeded maximum size limit.');
    }
    final detected = detectRasterImage(bytes);
    if (detected == null) {
      throw const UpstreamError('Upstream cover is not a valid raster image.');
    }
    await coversDirectory.create(recursive: true);
    final destination = File(
      await resolvePathWithinRootAsync(
        coversDirectory,
        '$normalizedToken${detected.extension}',
      ),
    );
    await atomicWriteFile(destination, bytes, posixMode: containerFileMode);
    return CachedCoverImage(bytes: bytes, contentType: detected.mimeType);
  }

  /// Returns a cached cover for [token], or computes and caches it once across
  /// concurrent callers via [loader].
  Future<CachedCoverImage?> getOrComputeCachedCover(
    String token,
    Future<Uint8List?> Function() loader,
  ) async {
    final normalizedToken = _validateToken(token);
    final cached = await _readFromDisk(normalizedToken);
    if (cached != null) {
      return cached;
    }
    final existingFuture = _inFlightComputes[normalizedToken];
    if (existingFuture != null) {
      return existingFuture;
    }
    final future = _computeAndCache(normalizedToken, loader);
    _inFlightComputes[normalizedToken] = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlightComputes[normalizedToken], future)) {
        final _ = _inFlightComputes.remove(normalizedToken);
      }
    }
  }

  Future<CachedCoverImage?> _computeAndCache(
    String normalizedToken,
    Future<Uint8List?> Function() loader,
  ) async {
    final rawBytes = await loader();
    if (rawBytes == null) {
      return null;
    }
    return storeCachedCover(normalizedToken, rawBytes);
  }

  /// Resolves an opaque 64-hex cover [token] from disk cache or upstream,
  /// deduplicating concurrent upstream fetches for the same token.
  Future<CachedCoverImage> fetchCover(String token) async {
    final normalizedToken = _validateToken(token);

    final cached = await _readFromDisk(normalizedToken);
    if (cached != null) {
      return cached;
    }

    final existingFuture = _inFlightComputes[normalizedToken];
    if (existingFuture != null) {
      final sharedResult = await existingFuture;
      if (sharedResult != null) {
        return sharedResult;
      }
    }

    final descriptor = _descriptors.get(normalizedToken);
    if (descriptor == null) {
      throw const NotFoundError('Cover reference was not found or expired.');
    }

    final future = _fetchAndCache(normalizedToken, descriptor);
    _inFlightComputes[normalizedToken] = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlightComputes[normalizedToken], future)) {
        final _ = _inFlightComputes.remove(normalizedToken);
      }
    }
  }

  Future<CachedCoverImage> _fetchAndCache(
    String normalizedToken,
    _CoverSourceDescriptor descriptor,
  ) async {
    final Uint8List rawBytes;
    if (descriptor.useRunner) {
      rawBytes = await fetchRunnerMedia(
        RunnerFetchMediaRequest(
          url: descriptor.url,
          allowedHosts: descriptor.allowedHosts,
          maxBytes: maxCoverBytes,
          jpProxyPolicy: descriptor.jpProxyPolicy,
          requireRasterImage: true,
        ),
      );
    } else {
      final allowedHosts = directCoverHostsResolver == null
          ? const <String>{}
          : await directCoverHostsResolver!();
      final validatedUri = validatePublicHttpUrl(
        descriptor.url,
        httpsOnly: true,
        allowedHosts: allowedHosts,
        exactHostOnly: true,
      );
      if (validatedUri == null) {
        throw const ForbiddenError(
          'Cover URL is not allowed for direct server fetch.',
        );
      }
      final http.Response response;
      try {
        response = await _publicHttpClient.get(validatedUri);
      } on DomainError {
        rethrow;
      } catch (error) {
        throw UpstreamError(
          'Failed to fetch cover image: ${_redactor.redactString(error.toString())}',
        );
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw UpstreamError(
          'Failed to fetch cover image (HTTP ${response.statusCode}).',
        );
      }
      rawBytes = response.bodyBytes;
    }

    return storeCachedCover(normalizedToken, rawBytes);
  }

  String _validateToken(String token) {
    final normalizedToken = token.trim().toLowerCase();
    if (!_tokenPattern.hasMatch(normalizedToken)) {
      throw const ValidationError(
        'Cover reference must be an opaque 64-character hex token.',
      );
    }
    return normalizedToken;
  }

  Future<CachedCoverImage?> _readFromDisk(String token) async {
    if (!await coversDirectory.exists()) {
      return null;
    }
    for (final extension in _cachedExtensions) {
      final file = File(
        await resolvePathWithinRootAsync(coversDirectory, '$token$extension'),
      );
      if (await file.exists()) {
        final bytes = await file.readAsBytes();
        final detected = detectRasterImage(bytes);
        if (detected != null) {
          return CachedCoverImage(bytes: bytes, contentType: detected.mimeType);
        }
      }
    }
    return null;
  }

  void close() {
    if (_ownsHttpClient) {
      _publicHttpClient.close();
    }
  }
}
