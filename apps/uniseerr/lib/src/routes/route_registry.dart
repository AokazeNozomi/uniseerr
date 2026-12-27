import 'dart:convert';
import 'dart:io';

import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf_router/shelf_router.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../services/auth_service.dart';

/// Request context key populated by `UniseerrApp` when a custom
/// `directHostResolver` is supplied.
const String directHostContextKey = 'uniseerr.direct_host';

/// Request context marker set to `true` when a custom `directHostResolver`
/// ran for the request, so an explicit `null` return is preserved instead of
/// falling back to `shelf.io.connection_info`.
const String directHostResolvedContextKey = 'uniseerr.direct_host_resolved';

/// Extracts a transport-neutral [AuthRequestContext] from a [shelf.Request].
AuthRequestContext authRequestContextFromShelf(shelf.Request request) {
  final resolverRan = request.context[directHostResolvedContextKey] == true;
  final overrideHost = request.context[directHostContextKey];
  String? remoteAddress;
  if (resolverRan) {
    remoteAddress = overrideHost is String ? overrideHost : null;
  } else if (overrideHost is String) {
    remoteAddress = overrideHost;
  } else {
    final info = request.context['shelf.io.connection_info'];
    if (info is HttpConnectionInfo) {
      remoteAddress = info.remoteAddress.address;
    }
  }
  return AuthRequestContext(
    uri: request.requestedUri,
    headersAll: request.headersAll,
    remoteAddress: remoteAddress,
    queryParameters: request.url.queryParameters,
  );
}

/// Registers `shelf_router` handlers while tracking every HTTP route for
/// OpenAPI parity verification via [verifyOpenApiRouteCoverage].
class RouteRegistry {
  RouteRegistry({Router? router}) : router = router ?? Router();

  final Router router;
  final List<RegisteredRoute> _routes = <RegisteredRoute>[];

  /// Unmodifiable snapshot of all registered routes.
  List<RegisteredRoute> get routes =>
      List<RegisteredRoute>.unmodifiable(_routes);

  /// Registers a route handler for [method] and [routePath].
  void add(String method, String routePath, Function handler) {
    final normalizedMethod = method.trim().toUpperCase();
    _routes.add(RegisteredRoute(method: normalizedMethod, path: routePath));
    router.add(normalizedMethod, routePath, handler);
  }

  void get(String routePath, Function handler) =>
      add('GET', routePath, handler);
  void post(String routePath, Function handler) =>
      add('POST', routePath, handler);
  void put(String routePath, Function handler) =>
      add('PUT', routePath, handler);
  void patch(String routePath, Function handler) =>
      add('PATCH', routePath, handler);
  void delete(String routePath, Function handler) =>
      add('DELETE', routePath, handler);
}

/// Returns a JSON `shelf.Response` with `no-store` caching.
shelf.Response jsonResponse(
  Object? body, {
  int statusCode = 200,
  Map<String, Object> extraHeaders = const <String, Object>{},
}) {
  return shelf.Response(
    statusCode,
    body: jsonEncode(body),
    headers: <String, Object>{
      'content-type': 'application/json; charset=utf-8',
      'cache-control': 'no-store',
      ...extraHeaders,
    },
  );
}

/// Returns a `204 No Content` response with optional headers.
shelf.Response noContentResponse({
  Map<String, Object> extraHeaders = const <String, Object>{},
}) {
  return shelf.Response(204, headers: extraHeaders);
}

/// Reads and strictly parses a JSON object request body with a size bound.
Future<Map<String, Object?>> readJsonObject(
  shelf.Request request, {
  int maxBytes = 1024 * 1024,
}) async {
  final contentLength = request.contentLength;
  if (contentLength != null && contentLength > maxBytes) {
    throw const ValidationError('Request body exceeds maximum allowed size.');
  }
  final bytes = <int>[];
  await for (final chunk in request.read()) {
    bytes.addAll(chunk);
    if (bytes.length > maxBytes) {
      throw const ValidationError('Request body exceeds maximum allowed size.');
    }
  }
  if (bytes.isEmpty) {
    return <String, Object?>{};
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(utf8.decode(bytes));
  } on FormatException {
    throw const ValidationError('Request body must be valid JSON.');
  }
  if (decoded is Map<String, Object?>) {
    return decoded;
  }
  if (decoded is Map) {
    return Map<String, Object?>.from(decoded);
  }
  throw const ValidationError('Request body must be a JSON object.');
}

/// Reads raw request bytes with a strict size limit.
Future<List<int>> readBoundedBytes(
  shelf.Request request, {
  int maxBytes = 1024 * 1024,
}) async {
  final contentLength = request.contentLength;
  if (contentLength != null && contentLength > maxBytes) {
    throw const ValidationError('Request body exceeds maximum allowed size.');
  }
  final bytes = <int>[];
  await for (final chunk in request.read()) {
    bytes.addAll(chunk);
    if (bytes.length > maxBytes) {
      throw const ValidationError('Request body exceeds maximum allowed size.');
    }
  }
  return bytes;
}

/// Parses a positive integer route parameter or throws [ValidationError].
int parsePositiveIntParam(String raw, String name) {
  final parsed = int.tryParse(raw.trim());
  if (parsed == null || parsed <= 0) {
    throw ValidationError(
      'Route parameter "$name" must be a positive integer.',
    );
  }
  return parsed;
}

/// Percent-decodes a route path parameter, converting malformed percent
/// encodings into [ValidationError] (`400`).
String decodePathParam(String raw, String name) {
  try {
    return Uri.decodeComponent(raw);
  } on ArgumentError {
    throw ValidationError('Route parameter "$name" has invalid URL encoding.');
  } on FormatException {
    throw ValidationError('Route parameter "$name" has invalid URL encoding.');
  }
}
