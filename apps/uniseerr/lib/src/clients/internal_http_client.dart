import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

final RegExp _digitsOnly = RegExp(r'^\d+$');
final RegExp _whitespacePattern = RegExp(r'\s');

/// Shared HTTP client wrapper for trusted internal homelab services (Radarr,
/// Sonarr, Whisparr, Scryer, Jellyfin, Komga, and Shoko).
///
/// Backed by [NoRedirectHttpClient] by default so API keys never leak across
/// redirects and private/LAN hostnames remain reachable. Validates `baseUrl`
/// strictly and redacts registered secrets from all error messages.
class InternalHttpClient {
  /// Default maximum response body size forwarded to [NoRedirectHttpClient].
  static const int defaultMaxResponseBytes = 10 * 1024 * 1024;

  InternalHttpClient({
    required String baseUrl,
    required this.serviceName,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 30),
    int maxResponseBytes = defaultMaxResponseBytes,
  }) : baseUri = normalizeBaseUri(baseUrl),
       httpClient =
           httpClient ??
           NoRedirectHttpClient(
             timeout: timeout,
             maxResponseBytes: maxResponseBytes,
           ),
       _ownsClient = httpClient == null,
       redactor = redactor ?? SecretRedactor();

  final Uri baseUri;
  final String serviceName;
  final http.Client httpClient;
  final bool _ownsClient;
  final SecretRedactor redactor;

  /// Strictly validates and parses an internal service base URL.
  static Uri normalizeBaseUri(String rawBaseUrl) {
    if (rawBaseUrl.isEmpty ||
        _containsControlCharacters(rawBaseUrl) ||
        rawBaseUrl.contains(r'\')) {
      throw ArgumentError.value(
        rawBaseUrl,
        'baseUrl',
        'Must be a valid http:// or https:// URL without control characters or backslashes.',
      );
    }
    final trimmed = rawBaseUrl.trim();
    if (trimmed.isEmpty || _whitespacePattern.hasMatch(trimmed)) {
      throw ArgumentError.value(
        rawBaseUrl,
        'baseUrl',
        'Must be a valid http:// or https:// URL without whitespace.',
      );
    }
    final rawAuthority = _extractRawAuthority(trimmed);
    if (rawAuthority == null ||
        rawAuthority.isEmpty ||
        rawAuthority.contains('@') ||
        !_hasValidOptionalPort(rawAuthority)) {
      throw ArgumentError.value(
        rawBaseUrl,
        'baseUrl',
        'Must be a valid http:// or https:// URL without userinfo or malformed ports.',
      );
    }
    final parsed = Uri.tryParse(trimmed);
    if (parsed == null ||
        !parsed.hasScheme ||
        !parsed.hasAuthority ||
        parsed.userInfo.isNotEmpty ||
        (parsed.scheme != 'http' && parsed.scheme != 'https') ||
        parsed.host.isEmpty) {
      throw ArgumentError.value(
        rawBaseUrl,
        'baseUrl',
        'Must be a valid http:// or https:// URL.',
      );
    }
    return parsed;
  }

  /// Resolves [apiPath] under [baseUri]'s path prefix with optional query
  /// parameters (null values are omitted).
  Uri buildUri(String apiPath, {Map<String, Object?>? queryParameters}) {
    final normalizedBase = baseUri.path.endsWith('/')
        ? baseUri.path.substring(0, baseUri.path.length - 1)
        : baseUri.path;
    final normalizedSuffix = apiPath.startsWith('/') ? apiPath : '/$apiPath';
    Map<String, String>? filteredQuery;
    if (queryParameters != null && queryParameters.isNotEmpty) {
      final entries = <String, String>{
        for (final entry in queryParameters.entries)
          if (entry.value != null) entry.key: '${entry.value}',
      };
      if (entries.isNotEmpty) {
        filteredQuery = entries;
      }
    }
    return baseUri.replace(
      path: '$normalizedBase$normalizedSuffix',
      queryParameters: filteredQuery,
    );
  }

  /// Builds a deep-link URL using [publicBaseUri] and raw path [segments].
  static String buildPublicDeepLink({
    required Uri publicBaseUri,
    required List<String> segments,
    Map<String, String>? queryParameters,
    String? fragment,
  }) {
    for (final segment in segments) {
      if (segment.isEmpty ||
          segment == '.' ||
          segment == '..' ||
          _containsControlCharacters(segment)) {
        throw const ValidationError('Invalid deep-link path segment.');
      }
    }
    final allSegments = <String>[
      ...publicBaseUri.pathSegments.where((segment) => segment.isNotEmpty),
      ...segments,
    ];
    final encodedPath = allSegments.isEmpty
        ? '/'
        : '/${allSegments.map(Uri.encodeComponent).join('/')}';
    return publicBaseUri
        .replace(
          path: encodedPath,
          queryParameters: queryParameters == null || queryParameters.isEmpty
              ? null
              : queryParameters,
          fragment: fragment,
        )
        .toString();
  }

  /// Sends [request] and converts transport errors into redacted
  /// [UpstreamError] exceptions while rethrowing [DomainError] unchanged.
  Future<http.Response> send(http.BaseRequest request) async {
    try {
      await HostPacer.shared.wait(request.url);
      final streamed = await httpClient.send(request);
      return await http.Response.fromStream(streamed);
    } on DomainError {
      rethrow;
    } catch (error) {
      throw UpstreamError(
        '$serviceName request failed: ${redactor.redactString(error.toString())}',
      );
    }
  }

  /// Sends a JSON HTTP request and decodes the response body.
  Future<Object?> sendJson(
    String method,
    String apiPath, {
    Map<String, String> headers = const <String, String>{},
    Map<String, Object?>? queryParameters,
    Object? body,
  }) async {
    final request = http.Request(
      method,
      buildUri(apiPath, queryParameters: queryParameters),
    );
    request.headers.addAll(<String, String>{
      'accept': 'application/json',
      ...headers,
    });
    if (body != null) {
      request.headers['content-type'] = 'application/json; charset=utf-8';
      request.body = jsonEncode(body);
    }
    final response = await send(request);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw mapHttpError(response.statusCode, response.body);
    }
    if (response.body.trim().isEmpty) {
      return const <String, Object?>{};
    }
    try {
      return jsonDecode(response.body);
    } on FormatException {
      throw UpstreamError('$serviceName returned invalid JSON.');
    }
  }

  /// Formats a redacted HTTP failure message.
  String formatHttpErrorMessage(int statusCode, String rawBody) {
    final safeBody = redactor.redactString(rawBody).trim();
    return safeBody.isEmpty
        ? 'HTTP $statusCode from $serviceName.'
        : 'HTTP $statusCode from $serviceName: $safeBody';
  }

  /// Maps an HTTP error status code to a typed [DomainError].
  DomainError mapHttpError(int statusCode, String rawBody) {
    final summary = formatHttpErrorMessage(statusCode, rawBody);
    return switch (statusCode) {
      400 => ValidationError(summary),
      401 => UnauthorizedError(summary),
      403 => ForbiddenError(summary),
      404 => NotFoundError(summary),
      409 => ConflictError(summary),
      429 => RateLimitError(summary),
      503 => ServiceUnavailableError(summary),
      _ => UpstreamError(summary),
    };
  }

  /// Closes the underlying HTTP client only if owned by this wrapper.
  void close() {
    if (_ownsClient) {
      httpClient.close();
    }
  }

  static bool _containsControlCharacters(String value) {
    for (var index = 0; index < value.length; index++) {
      final codeUnit = value.codeUnitAt(index);
      if (codeUnit < 0x20 || codeUnit == 0x7f) {
        return true;
      }
    }
    return false;
  }

  static String? _extractRawAuthority(String rawUrl) {
    final schemeSeparator = rawUrl.indexOf('://');
    if (schemeSeparator < 0) {
      return null;
    }
    final start = schemeSeparator + 3;
    var end = rawUrl.length;
    for (final delimiter in const <String>['/', '?', '#']) {
      final index = rawUrl.indexOf(delimiter, start);
      if (index >= 0 && index < end) {
        end = index;
      }
    }
    return rawUrl.substring(start, end);
  }

  static bool _hasValidOptionalPort(String rawAuthority) {
    if (rawAuthority.startsWith('[')) {
      final closeBracket = rawAuthority.indexOf(']');
      if (closeBracket < 0) {
        return false;
      }
      final remainder = rawAuthority.substring(closeBracket + 1);
      if (remainder.isEmpty) {
        return true;
      }
      if (!remainder.startsWith(':')) {
        return false;
      }
      return _isValidPortText(remainder.substring(1));
    }
    final colonIndex = rawAuthority.indexOf(':');
    if (colonIndex < 0) {
      return true;
    }
    if (rawAuthority.indexOf(':', colonIndex + 1) >= 0) {
      return false;
    }
    return _isValidPortText(rawAuthority.substring(colonIndex + 1));
  }

  static bool _isValidPortText(String portText) {
    if (portText.isEmpty || !_digitsOnly.hasMatch(portText)) {
      return false;
    }
    final port = int.tryParse(portText);
    return port != null && port >= 1 && port <= 65535;
  }
}
