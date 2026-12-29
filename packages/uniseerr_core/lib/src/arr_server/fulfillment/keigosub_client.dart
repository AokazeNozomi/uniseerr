import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import '../../errors/domain_errors.dart';
import '../../fulfillment/json_readers.dart';
import '../../security/secret_redactor.dart';
import '../../security/service_http_client.dart';

/// Response returned by KeigoSub when submitting a subtitle generation job.
@immutable
final class KeigoSubJobResult {
  const KeigoSubJobResult({
    required this.jobId,
    required this.status,
    required this.raw,
  });

  final String? jobId;
  final String status;
  final Map<String, Object?> raw;

  Map<String, Object?> toJson() => <String, Object?>{
    if (jobId != null) 'jobId': jobId,
    'status': status,
    'raw': raw,
  };
}

/// Subtitle status returned by KeigoSub `GET /api/v1/status`.
@immutable
final class KeigoSubStatus {
  const KeigoSubStatus({required this.status, required this.raw});

  final String status;
  final Map<String, Object?> raw;

  Map<String, Object?> toJson() => <String, Object?>{
    'status': status,
    'raw': raw,
  };
}

/// Result returned by KeigoSub `POST /api/v1/render-lrc`.
@immutable
final class KeigoSubRenderResult {
  const KeigoSubRenderResult({
    required this.ok,
    required this.lrcMode,
    required this.raw,
  });

  final bool ok;
  final String lrcMode;
  final Map<String, Object?> raw;

  Map<String, Object?> toJson() => <String, Object?>{
    'ok': ok,
    'lrcMode': lrcMode,
    'raw': raw,
  };
}

/// Generic HTTP client for the optional companion KeigoSub `/api/v1/` API.
///
/// Gracefully disables itself when `KEIGOSUB_URL` is unset or empty.
final class KeigoSubClient {
  KeigoSubClient({
    required String? baseUrl,
    required String? apiKey,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 30),
  }) : _apiKey = apiKey,
       _serviceClient = baseUrl == null || baseUrl.trim().isEmpty
           ? null
           : ServiceHttpClient(
               baseUrl: baseUrl,
               serviceName: 'KeigoSub',
               httpClient: httpClient,
               redactor: redactor,
               timeout: timeout,
             ) {
    _serviceClient?.redactor.register(apiKey);
  }

  final String? _apiKey;
  final ServiceHttpClient? _serviceClient;

  /// Returns `true` when `KEIGOSUB_URL` is configured.
  bool get isConfigured => _serviceClient != null;

  /// Submits a subtitle or translation job via `POST /api/v1/jobs`.
  Future<KeigoSubJobResult> submitJob({
    required String externalId,
    required String targetPath,
    String? title,
    String? groupName,
    List<String> castNames = const <String>[],
    List<String> scriptPaths = const <String>[],
    String source = 'phonarr',
    String? sourceLanguage,
    String? targetLanguage,
    String? lrcMode,
    Map<String, Object?> options = const <String, Object?>{},
  }) async {
    final json = await _sendJson(
      'POST',
      const <String>['api', 'v1', 'jobs'],
      body: <String, Object?>{
        'external_id': externalId,
        'target_path': targetPath,
        if (title != null && title.isNotEmpty) 'title': title,
        if (groupName != null && groupName.isNotEmpty) 'group_name': groupName,
        if (castNames.isNotEmpty) 'cast_names': castNames,
        if (scriptPaths.isNotEmpty) 'script_paths': scriptPaths,
        'source': source,
        if (sourceLanguage != null && sourceLanguage.isNotEmpty)
          'source_language': sourceLanguage,
        if (targetLanguage != null && targetLanguage.isNotEmpty)
          'target_language': targetLanguage,
        if (lrcMode != null && lrcMode.isNotEmpty) 'lrc_mode': lrcMode,
        if (options.isNotEmpty) 'options': options,
      },
    );
    return KeigoSubJobResult(
      jobId: json['job_id'] is String
          ? json['job_id'] as String
          : (json['id'] is String ? json['id'] as String : null),
      status: json['status'] is String ? json['status'] as String : 'queued',
      raw: json,
    );
  }

  /// Fetches job status via `GET /api/v1/status?external_id=...`.
  Future<KeigoSubStatus> getStatus(String externalId) async {
    final json = await _sendJson(
      'GET',
      const <String>['api', 'v1', 'status'],
      queryParameters: <String, Object?>{'external_id': externalId},
    );
    return KeigoSubStatus(
      status: json['status'] is String ? json['status'] as String : 'unknown',
      raw: json,
    );
  }

  /// Re-renders LRC lyrics output mode via `POST /api/v1/render-lrc`.
  Future<KeigoSubRenderResult> renderLrc({
    required String targetPath,
    required String lrcMode,
  }) async {
    final json = await _sendJson(
      'POST',
      const <String>['api', 'v1', 'render-lrc'],
      body: <String, Object?>{'target_path': targetPath, 'lrc_mode': lrcMode},
    );
    return KeigoSubRenderResult(
      ok: json['ok'] is bool ? json['ok'] as bool : true,
      lrcMode: lrcMode,
      raw: json,
    );
  }

  void close() => _serviceClient?.close();

  Future<Map<String, Object?>> _sendJson(
    String method,
    List<String> segments, {
    Map<String, Object?>? queryParameters,
    Map<String, Object?>? body,
  }) async {
    final client = _serviceClient;
    if (client == null) {
      throw const ServiceUnavailableError(
        'KeigoSub integration is not configured.',
      );
    }
    final request = http.Request(
      method,
      client.buildUriWithSegments(segments, queryParameters: queryParameters),
    )..headers['accept'] = 'application/json';
    final apiKey = _apiKey;
    if (apiKey != null && apiKey.isNotEmpty) {
      request.headers['x-api-key'] = apiKey;
      request.headers['authorization'] = 'Bearer $apiKey';
    }
    if (body != null) {
      request.headers['content-type'] = 'application/json; charset=utf-8';
      request.body = jsonEncode(body);
    }
    final response = await client.send(request);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final message = client.formatHttpErrorMessage(
        response.statusCode,
        response.body,
      );
      throw switch (response.statusCode) {
        400 => ValidationError(message),
        401 => UnauthorizedError(message),
        403 => ForbiddenError(message),
        404 => NotFoundError(message),
        409 => ConflictError(message),
        415 => UnsupportedMediaTypeError(message),
        429 => RateLimitError(message),
        503 => ServiceUnavailableError(message),
        _ => UpstreamError(message),
      };
    }
    if (response.body.isEmpty) {
      return const <String, Object?>{};
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      throw const UpstreamError('KeigoSub returned invalid JSON.');
    }
    if (decoded is! Map) {
      throw const UpstreamError('Expected JSON object from KeigoSub.');
    }
    return stringKeyMap(decoded);
  }
}
