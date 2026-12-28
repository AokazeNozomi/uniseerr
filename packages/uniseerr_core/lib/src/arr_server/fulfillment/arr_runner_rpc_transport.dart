import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../errors/domain_errors.dart';
import '../../fulfillment/runner_rpc_models.dart';
import '../../security/secret_redactor.dart';
import '../../security/service_http_client.dart';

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

  final String serviceName;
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
      throw mapError(response.statusCode, response.body);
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
    return <String, Object?>{
      for (final entry in decoded.entries)
        if (entry.key is String) entry.key as String: entry.value,
    };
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
    return StageArtifactResponse.fromJson(json);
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
      throw mapError(response.statusCode, response.body);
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
    return RunnerFetchMediaResponse.fromJson(json);
  }

  /// Maps an HTTP error response from the runner into a typed [DomainError],
  /// preserving structured `{"error": {"code": ..., "message": ...}}` fields
  /// when present.
  DomainError mapError(int statusCode, String rawBody) {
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
      429 => RateLimitError(message, code: code ?? 'rate_limited'),
      503 => ServiceUnavailableError(
        message,
        code: code ?? 'service_unavailable',
      ),
      _ => UpstreamError(message, code: code ?? 'upstream_error'),
    };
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
