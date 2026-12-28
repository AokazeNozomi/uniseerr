import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../errors/domain_errors.dart';
import '../files/image_magic.dart';
import '../fulfillment/runner_rpc_models.dart';
import '../security/public_http_client.dart';
import 'host_policy.dart';
import 'outbound_http_executor.dart';

/// Streaming remote media result returned by [RunnerMediaFetcher.fetchStream].
@immutable
final class RunnerStreamedMedia {
  const RunnerStreamedMedia({
    required this.contentType,
    required this.contentLength,
    required this.stream,
  });

  final String contentType;
  final int? contentLength;
  final Stream<List<int>> stream;
}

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
  static const int _rasterMagicPeekBytes = 16;

  final OutboundHttpExecutor httpExecutor;
  final int maxAllowedBytes;

  /// Fetches remote media bytes specified by [request].
  Future<RunnerFetchMediaResponse> fetch(
    RunnerFetchMediaRequest request,
  ) async {
    final normalizedHosts = _validateRequest(request);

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

  /// Fetches remote media specified by [request] as a bounded binary stream.
  ///
  /// When `request.requireRasterImage` is `true`, inspects up to the first 16
  /// bytes before returning and replays only those leading chunk(s) ahead of
  /// the remaining stream.
  Future<RunnerStreamedMedia> fetchStream(
    RunnerFetchMediaRequest request,
  ) async {
    final normalizedHosts = _validateRequest(request);

    final result = await httpExecutor.executeStream(
      url: request.url,
      method: 'GET',
      headers: request.headers,
      allowedHosts: normalizedHosts,
      jpProxyPolicy: request.jpProxyPolicy,
      maxBytes: request.maxBytes,
    );
    if (result.statusCode < 200 || result.statusCode >= 300) {
      await discardResponseStream(result.bodyStream);
      throw UpstreamError(
        'Media fetch failed with upstream HTTP ${result.statusCode}.',
      );
    }

    if (!request.requireRasterImage) {
      return RunnerStreamedMedia(
        contentType: _sanitizeContentType(result.headers['content-type']),
        contentLength: result.contentLength,
        stream: result.bodyStream,
      );
    }

    final iterator = StreamIterator<List<int>>(result.bodyStream);
    final leadingChunks = <List<int>>[];
    final headerBuilder = BytesBuilder(copy: false);
    var reachedEof = false;
    try {
      while (headerBuilder.length < _rasterMagicPeekBytes) {
        final hasNext = await iterator.moveNext();
        if (!hasNext) {
          reachedEof = true;
          break;
        }
        final chunk = iterator.current;
        if (chunk.isEmpty) {
          continue;
        }
        leadingChunks.add(chunk);
        final remaining = _rasterMagicPeekBytes - headerBuilder.length;
        headerBuilder.add(
          chunk.length <= remaining ? chunk : chunk.sublist(0, remaining),
        );
      }
    } catch (_) {
      try {
        await iterator.cancel();
      } on Object {
        // Preserve original stream error.
      }
      rethrow;
    }

    final detected = detectRasterImageContentType(headerBuilder.takeBytes());
    if (detected == null) {
      try {
        await iterator.cancel();
      } on Object {
        // Preserve UnsupportedMediaTypeError.
      }
      throw const UnsupportedMediaTypeError(
        'Fetched media is not a supported raster image.',
      );
    }

    return RunnerStreamedMedia(
      contentType: detected,
      contentLength: result.contentLength,
      stream: _replayAndContinue(
        leadingChunks,
        iterator,
        reachedEof: reachedEof,
      ),
    );
  }

  List<String> _validateRequest(RunnerFetchMediaRequest request) {
    if (request.maxBytes <= 0 || request.maxBytes > maxAllowedBytes) {
      throw ValidationError('maxBytes must be between 1 and $maxAllowedBytes.');
    }
    if (request.allowedHosts.isEmpty) {
      throw const ForbiddenError(
        'Media fetch blocked: allowedHosts must not be empty.',
      );
    }
    return normalizeAllowedHosts(request.allowedHosts);
  }

  static Stream<List<int>> _replayAndContinue(
    List<List<int>> leadingChunks,
    StreamIterator<List<int>> iterator, {
    required bool reachedEof,
  }) async* {
    try {
      for (final chunk in leadingChunks) {
        yield chunk;
      }
      if (!reachedEof) {
        while (await iterator.moveNext()) {
          yield iterator.current;
        }
      }
    } finally {
      try {
        await iterator.cancel();
      } on Object {
        // Ignore cancellation errors on aborted media streams.
      }
    }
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
