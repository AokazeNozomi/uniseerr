import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:uniseerr_core/uniseerr_core.dart';

import 'cookie_header.dart';
import 'manifest.dart';

const Set<String> _allowedHttpMethods = <String>{'GET', 'POST'};
const Set<String> _forbiddenRequestHeaders = <String>{
  'host',
  'content-length',
  'transfer-encoding',
  'connection',
  'proxy-authorization',
};

/// Resolved secret injection binding kept strictly on the Dart side of the
/// QuickJS boundary.
typedef ResolvedCredentialInjection = ({
  String key,
  MetadataCredentialInjection injection,
  String value,
  Map<String, String>? cookiePairs,
});

/// Validates and executes a single extension HTTP request plan with strict
/// host, method, path, header, query, credential-injection, content-type,
/// bounded UTF-8 decoding, and secret-echo enforcement.
///
/// Shared by `MetadataExtensionHost` and `CatalogExtension`.
Future<({int status, String body, String contentType, String? location})>
executeExtensionRequest({
  required String extensionId,
  required Map<String, Object?> plan,
  required http.Client client,
  required Set<String> allowedHosts,
  required List<String> manifestHosts,
  required List<ResolvedCredentialInjection> injections,
  required List<String> secrets,
  required int maxResponseBytes,
  String defaultAccept =
      'application/json, text/html, text/plain;q=0.9, */*;q=0.1',
  bool throwOnHttpError = false,
  String? skipInjectionSettingKey,
}) async {
  final host = resolveAndValidateHost(plan['host'], allowedHosts);
  final method = resolveAndValidateMethod(plan['method'], plan['body']);
  final path = validateRequestPath(plan['path']);
  final query = parseValidatedStringMap(plan['query'], field: 'query');
  final headers = parseValidatedHeaders(plan['headers']);

  final rawBody = plan['body'];
  String? requestBody;
  if (rawBody != null) {
    if (method == 'GET') {
      throw const ForbiddenError('GET requests cannot include a body.');
    }
    if (rawBody is String) {
      requestBody = rawBody;
      setHeaderIfAbsent(headers, 'content-type', 'text/plain; charset=utf-8');
    } else {
      requestBody = jsonEncode(rawBody);
      setHeaderIfAbsent(headers, 'content-type', 'application/json');
    }
  }

  setHeaderIfAbsent(headers, 'accept', defaultAccept);
  applyScopedInjections(
    host: host,
    query: query,
    headers: headers,
    manifestHosts: manifestHosts,
    injections: injections,
    skipSettingKey: skipInjectionSettingKey,
  );

  final url = Uri.https(host, path, query.isEmpty ? null : query);
  final request = http.Request(method, url)..followRedirects = false;
  request.headers.addAll(headers);
  if (requestBody != null) {
    request.body = requestBody;
  }

  final streamed = await sendExtensionRequest(
    extensionId: extensionId,
    client: client,
    request: request,
  );

  if (throwOnHttpError &&
      (streamed.statusCode < 200 || streamed.statusCode >= 300)) {
    await cancelResponseStream(streamed);
    if (streamed.statusCode == 404) {
      throw NotFoundError('$extensionId item not found.');
    }
    if (streamed.statusCode == 429) {
      throw RateLimitError('$extensionId rate limit exceeded.');
    }
    throw UpstreamError(
      '$extensionId request failed (HTTP ${streamed.statusCode}).',
    );
  }

  final response = await readAndValidateResponse(
    streamed,
    maxResponseBytes: maxResponseBytes,
    secrets: secrets,
    extensionId: extensionId,
  );
  final location = sanitizeLocationHeader(
    streamed.headers['location'],
    url,
    secrets,
  );

  return (
    status: streamed.statusCode,
    body: response.body,
    contentType: response.contentType,
    location: location,
  );
}

/// Validates [rawHost] against [allowedHosts], defaulting when exactly one
/// host is allowlisted.
String resolveAndValidateHost(Object? rawHost, Set<String> allowedHosts) {
  if (rawHost == null) {
    if (allowedHosts.length == 1) {
      return allowedHosts.single;
    }
    throw const ForbiddenError(
      'Provider request must specify an allowed host.',
    );
  }
  if (rawHost is! String) {
    throw const ForbiddenError('Invalid provider request host.');
  }
  if (!allowedHosts.contains(rawHost)) {
    throw const ForbiddenError('Provider request host is not allowed.');
  }
  return rawHost;
}

/// Validates [rawMethod] (`GET` or `POST`), defaulting from [body] presence.
String resolveAndValidateMethod(Object? rawMethod, Object? body) {
  if (rawMethod == null) {
    return body == null ? 'GET' : 'POST';
  }
  if (rawMethod is! String) {
    throw const ForbiddenError('Invalid provider HTTP method.');
  }
  final upper = rawMethod.toUpperCase();
  if (!_allowedHttpMethods.contains(upper)) {
    throw const ForbiddenError('Unsupported provider HTTP method.');
  }
  return upper;
}

/// Strictly validates an extension request path, rejecting non-root,
/// protocol-relative, scheme-bearing, backslash, query, fragment, control, and
/// dot-segment paths.
String validateRequestPath(Object? rawPath) {
  if (rawPath is! String ||
      !rawPath.startsWith('/') ||
      rawPath.startsWith('//') ||
      rawPath.contains('://') ||
      rawPath.contains(r'\') ||
      rawPath.contains('?') ||
      rawPath.contains('#') ||
      containsControlCharacters(rawPath) ||
      rawPath.split('/').any((segment) => segment == '..' || segment == '.')) {
    throw const ForbiddenError('Invalid provider path.');
  }
  return rawPath;
}

/// Validates a map of string keys to non-null scalar values without control
/// characters.
Map<String, String> parseValidatedStringMap(
  Object? raw, {
  required String field,
}) {
  if (raw == null) return <String, String>{};
  if (raw is! Map) {
    throw ForbiddenError('Provider request $field must be an object.');
  }
  final result = <String, String>{};
  for (final entry in raw.entries) {
    final key = entry.key;
    final value = entry.value;
    if (key is! String ||
        value == null ||
        containsControlCharacters(key) ||
        containsControlCharacters(value.toString())) {
      throw ForbiddenError('Invalid provider request $field entry.');
    }
    result[key] = value.toString();
  }
  return result;
}

/// Validates request header names and values, blocking hop-by-hop and
/// proxy-credential headers.
Map<String, String> parseValidatedHeaders(Object? raw) {
  final parsed = parseValidatedStringMap(raw, field: 'headers');
  final validated = <String, String>{};
  for (final entry in parsed.entries) {
    if (!isValidHttpToken(entry.key) ||
        _forbiddenRequestHeaders.contains(entry.key.toLowerCase())) {
      throw const ForbiddenError('Invalid provider request header.');
    }
    validated[entry.key] = entry.value;
  }
  return validated;
}

/// Applies scoped Dart-side credential injections matching [host] to [query]
/// and [headers].
void applyScopedInjections({
  required String host,
  required Map<String, String> query,
  required Map<String, String> headers,
  required List<String> manifestHosts,
  required List<ResolvedCredentialInjection> injections,
  String? skipSettingKey,
}) {
  for (final entry in injections) {
    if (skipSettingKey != null && entry.key == skipSettingKey) {
      continue;
    }
    final injection = entry.injection;
    final value = entry.value;
    final scopedHosts = injection.hosts ?? manifestHosts;
    if (!scopedHosts.contains(host)) {
      continue;
    }
    switch (injection.kind) {
      case 'query':
        query[injection.name] = value;
      case 'header':
        headers.removeWhere(
          (key, _) => key.toLowerCase() == injection.name.toLowerCase(),
        );
        headers[injection.name] = value;
      case 'cookie':
        final existing = popCookieHeader(headers);
        final merged = <String, String>{
          if (existing != null)
            ...parseCookieHeaderPairs(existing, strict: false),
          injection.name: value,
        };
        headers['cookie'] = formatCookiePairs(merged);
      case 'cookie_header':
        final pairs = entry.cookiePairs ?? parseCookieHeaderPairs(value);
        final existing = popCookieHeader(headers);
        final merged = <String, String>{
          if (existing != null)
            ...parseCookieHeaderPairs(existing, strict: false),
          ...pairs,
        };
        headers['cookie'] = formatCookiePairs(merged);
    }
  }
}

/// Sets [name] to [value] in [headers] only if no case-insensitive match is
/// already present.
void setHeaderIfAbsent(Map<String, String> headers, String name, String value) {
  final lower = name.toLowerCase();
  if (!headers.keys.any((key) => key.toLowerCase() == lower)) {
    headers[name] = value;
  }
}

/// Dispatches [request] via [client] after pacing on [HostPacer.shared],
/// rethrowing [DomainError] and mapping transport failures to [UpstreamError].
Future<http.StreamedResponse> sendExtensionRequest({
  required String extensionId,
  required http.Client client,
  required http.Request request,
}) async {
  try {
    await HostPacer.shared.wait(request.url);
    return await client.send(request);
  } on DomainError {
    rethrow;
  } catch (_) {
    throw UpstreamError('$extensionId request failed.');
  }
}

/// Cancels an unread [http.StreamedResponse] stream to release sockets.
Future<void> cancelResponseStream(http.StreamedResponse streamed) async {
  try {
    await streamed.stream
        .listen((_) {}, onError: (Object _) {}, cancelOnError: true)
        .cancel();
  } on Object {
    // Ignore cancellation errors on discarded responses.
  }
}

/// Validates response `Content-Type` (including control characters), reads at
/// most [maxResponseBytes], decodes strict UTF-8, and rejects echoed [secrets].
Future<({String body, String contentType})> readAndValidateResponse(
  http.StreamedResponse streamed, {
  required int maxResponseBytes,
  required List<String> secrets,
  required String extensionId,
}) async {
  final rawContentType = streamed.headers['content-type'];
  final contentType = _normalizeContentType(rawContentType);
  if ((rawContentType != null && containsControlCharacters(rawContentType)) ||
      !_isSupportedTextContentType(contentType)) {
    await cancelResponseStream(streamed);
    throw UpstreamError('$extensionId returned unsupported content type.');
  }

  final bytes = await _readBoundedResponseBody(
    streamed,
    maxResponseBytes: maxResponseBytes,
  );
  final String raw;
  try {
    raw = utf8.decode(bytes);
  } on FormatException {
    throw UpstreamError('$extensionId returned invalid UTF-8 response.');
  }

  for (final secret in secrets) {
    if (containsSecret(raw, secret)) {
      throw const UpstreamError('Unexpected credential in response.');
    }
  }

  return (body: raw, contentType: contentType);
}

/// Strips query/fragment/userinfo from [uri] before exposing it to JavaScript,
/// returning `null` if any secret appears in the resulting URL.
String? sanitizeUrlForJs(Uri uri, List<String> secrets) {
  final scheme = uri.scheme.toLowerCase();
  if ((scheme != 'http' && scheme != 'https') || uri.host.isEmpty) {
    return null;
  }
  final sanitized = Uri(
    scheme: scheme,
    host: uri.host.toLowerCase(),
    path: uri.path,
  ).toString();
  for (final secret in secrets) {
    if (containsSecret(sanitized, secret)) {
      return null;
    }
  }
  return sanitized;
}

/// Resolves and sanitizes a `Location` header relative to [baseUri] for JS.
String? sanitizeLocationHeader(
  String? rawLocation,
  Uri baseUri,
  List<String> secrets,
) {
  if (rawLocation == null ||
      rawLocation.isEmpty ||
      containsControlCharacters(rawLocation) ||
      rawLocation.contains(r'\')) {
    return null;
  }
  final Uri resolved;
  try {
    resolved = baseUri.resolve(rawLocation);
  } on FormatException {
    return null;
  }
  return sanitizeUrlForJs(resolved, secrets);
}

/// Returns `true` when [body] contains [secret] raw or percent-encoded.
bool containsSecret(String body, String secret) {
  return body.contains(secret) ||
      body.contains(Uri.encodeQueryComponent(secret)) ||
      body.contains(Uri.encodeComponent(secret));
}

Future<List<int>> _readBoundedResponseBody(
  http.StreamedResponse streamed, {
  required int maxResponseBytes,
}) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in streamed.stream) {
    if (builder.length + chunk.length > maxResponseBytes) {
      throw UpstreamError(
        'Response exceeded maximum allowed size of $maxResponseBytes bytes.',
        code: 'response_size_exceeded',
      );
    }
    builder.add(chunk);
  }
  return builder.takeBytes();
}

String _normalizeContentType(String? rawHeader) {
  if (rawHeader == null || rawHeader.isEmpty) return '';
  final semicolon = rawHeader.indexOf(';');
  final mediaType = semicolon >= 0
      ? rawHeader.substring(0, semicolon)
      : rawHeader;
  return mediaType.trim().toLowerCase();
}

bool _isSupportedTextContentType(String contentType) {
  if (contentType.isEmpty) return true;
  if (contentType.startsWith('text/')) return true;
  if (contentType == 'application/json' || contentType.endsWith('+json')) {
    return true;
  }
  if (contentType == 'application/xml' ||
      contentType.endsWith('+xml') ||
      contentType == 'application/xhtml+xml') {
    return true;
  }
  return false;
}
