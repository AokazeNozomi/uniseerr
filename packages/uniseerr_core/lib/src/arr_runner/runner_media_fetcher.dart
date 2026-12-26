import 'dart:convert';
import 'dart:typed_data';

import '../errors/domain_errors.dart';
import '../files/image_magic.dart';
import '../fulfillment/runner_rpc_models.dart';
import 'host_policy.dart';
import 'outbound_http_executor.dart';

/// Detects canonical raster image MIME type strictly from leading magic bytes.
///
/// Supports JPEG, PNG, WebP, GIF (`GIF87a`/`GIF89a`), and BMP. Returns `null`
/// for SVG, HTML, XML, PDF, and any unrecognized payload.
String? detectRasterImageContentType(Uint8List bytes) =>
    detectRasterImage(bytes)?.mimeType;

/// Executes bounded authenticated remote page and cover fetches under strict
/// `allowedHosts`, public egress, DNS-checked Japanese proxy hops, and
/// magic-byte raster image verification.
final class RunnerMediaFetcher {
  const RunnerMediaFetcher({
    required this.httpExecutor,
    this.maxAllowedBytes = defaultMaxAllowedBytes,
  });

  /// Maximum allowed payload size per page or cover fetch (64 MiB).
  static const int defaultMaxAllowedBytes = 64 * 1024 * 1024;

  final OutboundHttpExecutor httpExecutor;
  final int maxAllowedBytes;

  /// Fetches remote media bytes specified by [request].
  Future<RunnerFetchMediaResponse> fetch(
    RunnerFetchMediaRequest request,
  ) async {
    if (request.maxBytes <= 0 || request.maxBytes > maxAllowedBytes) {
      throw ValidationError('maxBytes must be between 1 and $maxAllowedBytes.');
    }
    if (request.allowedHosts.isEmpty) {
      throw const ForbiddenError(
        'Media fetch blocked: allowedHosts must not be empty.',
      );
    }
    final normalizedHosts = normalizeAllowedHosts(request.allowedHosts);

    final result = await httpExecutor.execute(
      url: request.url,
      method: 'GET',
      headers: request.headers,
      allowedHosts: normalizedHosts,
      jpProxyPolicy: request.jpProxyPolicy,
      maxBytes: request.maxBytes,
    );
    if (result.statusCode < 200 || result.statusCode >= 300) {
      throw UpstreamError(
        'Media fetch failed with upstream HTTP ${result.statusCode}.',
      );
    }

    final String contentType;
    if (request.requireRasterImage) {
      final detected = detectRasterImageContentType(result.bodyBytes);
      if (detected == null) {
        throw const UnsupportedMediaTypeError(
          'Fetched media is not a supported raster image.',
        );
      }
      contentType = detected;
    } else {
      contentType = _sanitizeContentType(result.headers['content-type']);
    }

    return RunnerFetchMediaResponse(
      contentType: contentType,
      sizeBytes: result.bodyBytes.length,
      base64Bytes: base64Encode(result.bodyBytes),
    );
  }

  static String _sanitizeContentType(String? rawContentType) {
    if (rawContentType == null || rawContentType.trim().isEmpty) {
      return 'application/octet-stream';
    }
    final candidate = rawContentType.split(';').first.trim().toLowerCase();
    if (candidate.isEmpty || containsControlCharacters(candidate)) {
      return 'application/octet-stream';
    }
    return candidate;
  }
}
