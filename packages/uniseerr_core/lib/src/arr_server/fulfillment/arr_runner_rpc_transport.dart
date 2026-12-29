import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;

import '../../errors/domain_errors.dart';
import '../../files/path_safety.dart';
import '../../fulfillment/json_readers.dart';
import '../../fulfillment/media_stream_framing.dart';
import '../../fulfillment/runner_rpc_models.dart';
import '../../security/http_io_helpers.dart';
import '../../security/secret_redactor.dart';
import '../../security/service_http_client.dart';
import '../../security/url_policy.dart';

/// Result returned by [ArrRunnerRpcTransport.streamMediaToFile].
@immutable
final class StreamedMediaFileResult {
  const StreamedMediaFileResult({
    required this.file,
    required this.contentType,
    required this.sizeBytes,
  });

  final File file;
  final String contentType;
  final int sizeBytes;
}

/// Shared authenticated JSON RPC transport for `*arr` receiver servers calling
/// isolated runner sidecars (`inkarr-runner`, `phonarr-runner`).
///
/// Owns a single [SecretRedactor] instance shared with [ServiceHttpClient] so
/// the runner token is consistently redacted across transport errors and mapped
/// HTTP error responses.
final class ArrRunnerRpcTransport {
  ArrRunnerRpcTransport({
    required String? baseUrl,
    required String? token,
    required this.serviceName,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 60),
    required int maxResponseBytes,
  }) : _token = token,
       timeout = timeout,
       redactor = redactor ?? SecretRedactor() {
    this.redactor.register(token);
    _serviceClient =
        (baseUrl == null ||
            baseUrl.trim().isEmpty ||
            token == null ||
            token.isEmpty)
        ? null
        : ServiceHttpClient(
            baseUrl: baseUrl,
            serviceName: serviceName,
            httpClient: httpClient,
            redactor: this.redactor,
            timeout: timeout,
            maxResponseBytes: maxResponseBytes,
          );
  }

  static const int _maxErrorBodyBytes = 64 * 1024;
  static const Duration _maxRetryAfter = Duration(hours: 24);
  static final RegExp _digitsOnly = RegExp(r'^\d+$');
  static final Random _secureRandom = Random.secure();

  final String serviceName;
  final Duration timeout;
  final String? _token;
  final SecretRedactor redactor;
  late final ServiceHttpClient? _serviceClient;

  /// Returns `true` when both runner base URL and token are configured.
  bool get isConfigured =>
      _serviceClient != null && _token != null && _token.isNotEmpty;

  /// Sends an authenticated JSON `POST` request to [segments] and decodes the
  /// JSON object response.
  Future<Map<String, Object?>> postJson(
    List<String> segments,
    Map<String, Object?> body,
  ) async {
    final client = _requireClient();
    final request = http.Request('POST', client.buildUriWithSegments(segments))
      ..headers.addAll(_headers())
      ..headers['content-type'] = 'application/json; charset=utf-8'
      ..body = jsonEncode(body);
    final response = await client.send(request);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw mapError(
        response.statusCode,
        response.body,
        headers: response.headers,
      );
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      throw UpstreamError('$serviceName returned invalid JSON.');
    }
    if (decoded is! Map) {
      throw UpstreamError('Expected JSON object response from $serviceName.');
    }
    return stringKeyMap(decoded);
  }

  /// Stages a verified extension artifact inside the runner sidecar.
  Future<StageArtifactResponse> stageArtifact(
    StageArtifactRequest request,
  ) async {
    final json = await postJson(const <String>[
      'rpc',
      'v1',
      'artifacts',
      'stage',
    ], request.toJson());
    try {
      return StageArtifactResponse.fromJson(json);
    } on FormatException catch (error) {
      throw UpstreamError(
        'Malformed stage response from $serviceName: ${error.message}',
      );
    }
  }

  /// Deletes a previously staged artifact from the runner sidecar.
  Future<void> deleteArtifact(String stagedId) async {
    final client = _requireClient();
    final response = await client.send(
      http.Request(
        'DELETE',
        client.buildUriWithSegments(<String>[
          'rpc',
          'v1',
          'artifacts',
          stagedId,
        ]),
      )..headers.addAll(_headers()),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw mapError(
        response.statusCode,
        response.body,
        headers: response.headers,
      );
    }
  }

  /// Fetches remote media bytes through the runner's egress-sandboxed proxy.
  Future<RunnerFetchMediaResponse> fetchMedia(
    RunnerFetchMediaRequest request,
  ) async {
    final json = await postJson(const <String>[
      'rpc',
      'v1',
      'media',
      'fetch',
    ], request.toJson());
    try {
      return RunnerFetchMediaResponse.fromJson(json);
    } on FormatException catch (error) {
      throw UpstreamError(
        'Malformed media fetch response from $serviceName: ${error.message}',
      );
    }
  }

  /// Streams remote media bytes from `POST /rpc/v1/media/stream` directly into
  /// [destinationFile] via an exclusively created sibling temporary file.
  Future<StreamedMediaFileResult> streamMediaToFile(
    RunnerFetchMediaRequest request,
    File destinationFile, {
    int? maxBytes,
    Duration? timeout,
  }) async {
    final client = _requireClient();
    final effectiveMaxBytes = maxBytes == null
        ? request.maxBytes
        : min(request.maxBytes, maxBytes);
    if (effectiveMaxBytes <= 0) {
      throw const ValidationError('maxBytes must be positive.');
    }
    final effectiveTimeout = timeout ?? this.timeout;
    if (effectiveTimeout <= Duration.zero) {
      throw const ValidationError('timeout must be positive.');
    }
    final deadline = DateTime.now().add(effectiveTimeout);

    final httpRequest =
        http.Request(
            'POST',
            client.buildUriWithSegments(const <String>[
              'rpc',
              'v1',
              'media',
              'stream',
            ]),
          )
          ..headers.addAll(<String, String>{
            'x-runner-token': _token!,
            'accept': 'application/octet-stream, application/json',
            'content-type': 'application/json; charset=utf-8',
          })
          ..body = jsonEncode(request.toJson());

    final sendRemaining = deadline.difference(DateTime.now());
    if (sendRemaining <= Duration.zero) {
      throw UpstreamError('$serviceName media stream timed out.');
    }
    final http.StreamedResponse response;
    final sendFuture = client.sendStreamed(httpRequest);
    try {
      response = await sendFuture.timeout(sendRemaining);
    } on TimeoutException {
      unawaited(
        sendFuture.then(
          (lateResponse) => discardResponseStream(lateResponse.stream),
          onError: (Object _) {},
        ),
      );
      throw UpstreamError('$serviceName media stream timed out.');
    }

    if (response.statusCode < 200 || response.statusCode >= 300) {
      final errorBytes = await readBoundedResponseBytes(
        response.stream,
        maxBytes: _maxErrorBodyBytes,
        deadline: deadline,
        timeoutMessage: '$serviceName media stream error response timed out.',
      );
      final errorBody = utf8.decode(errorBytes, allowMalformed: true);
      throw mapError(response.statusCode, errorBody, headers: response.headers);
    }

    final framing = response.headers[mediaStreamFramingHeader];
    if (framing != mediaStreamFramingVersion) {
      await discardResponseStream(response.stream);
      throw UpstreamError(
        '$serviceName returned unexpected media stream framing.',
      );
    }

    final rawDeclaredLength = response.headers[mediaStreamContentLengthHeader];
    final int? declaredLength;
    if (rawDeclaredLength != null && rawDeclaredLength.trim().isNotEmpty) {
      final parsed = int.tryParse(rawDeclaredLength.trim());
      if (parsed == null || parsed < 0) {
        await discardResponseStream(response.stream);
        throw UpstreamError(
          '$serviceName returned invalid $mediaStreamContentLengthHeader header.',
        );
      }
      declaredLength = parsed;
    } else {
      declaredLength = null;
    }
    if (declaredLength != null && declaredLength > effectiveMaxBytes) {
      await discardResponseStream(response.stream);
      throw UpstreamError(
        'Response exceeded maximum allowed size of $effectiveMaxBytes bytes.',
        code: 'response_size_exceeded',
      );
    }

    final parent = destinationFile.parent;
    final tokenBytes = List<int>.generate(8, (_) => _secureRandom.nextInt(256));
    final tokenHex = tokenBytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
    final tempFile = File(
      path.join(
        parent.path,
        '.${path.basename(destinationFile.path)}.$tokenHex.tmp',
      ),
    );
    var tempCreated = false;
    var totalBytes = 0;
    final reader = MediaStreamFrameReader(
      response.stream,
      deadline: deadline,
      timeoutMessage: '$serviceName media stream timed out.',
    );
    try {
      if (await FileSystemEntity.type(parent.path, followLinks: false) ==
              FileSystemEntityType.link ||
          await FileSystemEntity.type(
                destinationFile.path,
                followLinks: false,
              ) ==
              FileSystemEntityType.link) {
        throw const ForbiddenError('Access to path is forbidden.');
      }
      await parent.create(recursive: true);
      await applyContainerPermissionsAsync(parent.path, isDirectory: true);

      await tempFile.create(exclusive: true);
      tempCreated = true;
      final raf = await tempFile.open(mode: FileMode.writeOnly);
      var rafClosed = false;
      try {
        var sawEndFrame = false;
        while (!sawEndFrame) {
          final tag = await reader.readTag();
          if (tag == null) {
            break;
          }
          switch (tag) {
            case mediaStreamDataFrame:
              final frameLength = await reader.readUint32BigEndian(
                eofMessage:
                    '$serviceName media stream truncated in data frame header.',
              );
              if (frameLength > maxMediaStreamDataFrameBytes) {
                throw UpstreamError(
                  '$serviceName media stream data frame exceeded maximum size '
                  'of $maxMediaStreamDataFrameBytes bytes.',
                );
              }
              if (frameLength > effectiveMaxBytes - totalBytes) {
                throw UpstreamError(
                  'Response exceeded maximum allowed size of '
                  '$effectiveMaxBytes bytes.',
                  code: 'response_size_exceeded',
                );
              }
              await reader.pipeExactBytes(
                frameLength,
                (slice) => raf.writeFrom(slice),
                eofMessage:
                    '$serviceName media stream truncated in data frame payload.',
              );
              totalBytes += frameLength;
            case mediaStreamErrorFrame:
              final frameLength = await reader.readUint32BigEndian(
                eofMessage:
                    '$serviceName media stream truncated in error frame header.',
              );
              if (frameLength > maxMediaStreamErrorFrameBytes) {
                throw UpstreamError(
                  '$serviceName media stream error frame exceeded maximum size '
                  'of $maxMediaStreamErrorFrameBytes bytes.',
                );
              }
              final errorBytes = await reader.readExactBytes(
                frameLength,
                eofMessage:
                    '$serviceName media stream truncated in error frame payload.',
              );
              final errorFrame = parseMediaStreamErrorFrame(
                errorBytes,
                serviceName: serviceName,
              );
              throw mapError(errorFrame.statusCode, errorFrame.rawBody);
            case mediaStreamEndFrame:
              final expectedTotalBytes = await reader.readUint64BigEndian(
                eofMessage:
                    '$serviceName media stream truncated in end-of-stream frame.',
              );
              if (expectedTotalBytes != totalBytes) {
                throw UpstreamError(
                  '$serviceName media stream length mismatch: expected '
                  '$expectedTotalBytes bytes, received $totalBytes bytes.',
                );
              }
              sawEndFrame = true;
            default:
              throw UpstreamError(
                '$serviceName returned unknown media stream frame tag: $tag.',
              );
          }
        }
        if (!sawEndFrame) {
          throw UpstreamError(
            '$serviceName media stream truncated before end-of-stream frame.',
          );
        }
        if (await reader.readTag() != null) {
          throw UpstreamError(
            '$serviceName returned unexpected trailing data after end-of-stream frame.',
          );
        }
        if (declaredLength != null && totalBytes != declaredLength) {
          throw UpstreamError(
            '$serviceName media stream truncated: expected $declaredLength bytes, received $totalBytes bytes.',
          );
        }
        await raf.flush();
        await raf.close();
        rafClosed = true;
      } finally {
        if (!rafClosed) {
          try {
            await raf.close();
          } on Object {
            // Preserve original error during cleanup.
          }
        }
      }

      await applyContainerPermissionsAsync(
        tempFile.path,
        mode: containerFileMode,
      );
      final promoted = await tempFile.rename(destinationFile.path);
      tempCreated = false;
      await applyContainerPermissionsAsync(
        promoted.path,
        mode: containerFileMode,
      );
      return StreamedMediaFileResult(
        file: promoted,
        contentType: _sanitizeMediaContentType(
          response.headers['x-media-content-type'] ??
              response.headers['content-type'],
        ),
        sizeBytes: totalBytes,
      );
    } catch (_) {
      if (tempCreated && await tempFile.exists()) {
        try {
          await tempFile.delete();
        } on FileSystemException {
          // Best-effort cleanup of staging file.
        }
      }
      rethrow;
    } finally {
      if (reader.streamSubscribed) {
        await reader.cancel();
      } else {
        await discardResponseStream(response.stream);
      }
    }
  }

  static String _sanitizeMediaContentType(String? rawContentType) {
    if (rawContentType == null || rawContentType.trim().isEmpty) {
      return 'application/octet-stream';
    }
    final candidate = rawContentType.split(';').first.trim().toLowerCase();
    if (candidate.isEmpty || containsControlCharacters(candidate)) {
      return 'application/octet-stream';
    }
    return candidate;
  }

  /// Maps an HTTP error response from the runner into a typed [DomainError],
  /// preserving structured `{"error": {"code": ..., "message": ...}}` fields
  /// when present.
  DomainError mapError(
    int statusCode,
    String rawBody, {
    Map<String, String>? headers,
  }) {
    final parsed = _parseStructuredError(rawBody);
    final code = parsed?.code;
    final message = parsed?.message != null
        ? redactor.redactString(parsed!.message!)
        : (_serviceClient?.formatHttpErrorMessage(statusCode, rawBody) ??
              _fallbackErrorMessage(statusCode, rawBody));

    return switch (statusCode) {
      400 => ValidationError(message, code: code ?? 'validation_error'),
      401 => UnauthorizedError(message, code: code ?? 'unauthorized'),
      403 => ForbiddenError(message, code: code ?? 'forbidden'),
      404 => NotFoundError(message, code: code ?? 'not_found'),
      409 => ConflictError(message, code: code ?? 'conflict'),
      415 => UnsupportedMediaTypeError(
        message,
        code: code ?? 'unsupported_media_type',
      ),
      429 => RateLimitError(
        message,
        code: code ?? 'rate_limited',
        retryAfter: _parseRetryAfter(headers),
      ),
      503 => ServiceUnavailableError(
        message,
        code: code ?? 'service_unavailable',
      ),
      _ => UpstreamError(message, code: code ?? 'upstream_error'),
    };
  }

  static Duration? _parseRetryAfter(Map<String, String>? headers) {
    if (headers == null || headers.isEmpty) {
      return null;
    }
    String? rawValue;
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == 'retry-after') {
        rawValue = entry.value.trim();
        break;
      }
    }
    if (rawValue == null || rawValue.isEmpty) {
      return null;
    }
    if (_digitsOnly.hasMatch(rawValue)) {
      final parsedSeconds = int.tryParse(rawValue);
      if (parsedSeconds == null || parsedSeconds > _maxRetryAfter.inSeconds) {
        return _maxRetryAfter;
      }
      return Duration(seconds: parsedSeconds);
    }
    try {
      final retryAt = HttpDate.parse(rawValue).toUtc();
      final delta = retryAt.difference(DateTime.now().toUtc());
      if (delta.isNegative) {
        return Duration.zero;
      }
      if (delta > _maxRetryAfter) {
        return _maxRetryAfter;
      }
      return delta;
    } on HttpException {
      return null;
    } on FormatException {
      return null;
    }
  }

  /// Releases the underlying HTTP client when owned by this transport.
  void close() => _serviceClient?.close();

  ServiceHttpClient _requireClient() {
    final client = _serviceClient;
    if (client == null || _token == null || _token.isEmpty) {
      throw const ServiceUnavailableError(
        'Runner RPC client is not configured.',
      );
    }
    return client;
  }

  Map<String, String> _headers() => <String, String>{
    'x-runner-token': _token!,
    'accept': 'application/json',
  };

  String _fallbackErrorMessage(int statusCode, String rawBody) {
    final safeBody = redactor.redactString(rawBody).trim();
    return safeBody.isEmpty
        ? 'HTTP $statusCode from $serviceName.'
        : 'HTTP $statusCode from $serviceName: $safeBody';
  }

  static ({String? code, String? message})? _parseStructuredError(
    String rawBody,
  ) {
    final trimmed = rawBody.trim();
    if (trimmed.isEmpty || !trimmed.startsWith('{')) {
      return null;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(trimmed);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) {
      return null;
    }
    final error = decoded['error'];
    if (error is! Map) {
      return null;
    }
    final rawCode = error['code'];
    final rawMessage = error['message'];
    final code = rawCode is String && rawCode.trim().isNotEmpty
        ? rawCode.trim()
        : null;
    final message = rawMessage is String && rawMessage.trim().isNotEmpty
        ? rawMessage.trim()
        : null;
    if (code == null && message == null) {
      return null;
    }
    return (code: code, message: message);
  }
}
