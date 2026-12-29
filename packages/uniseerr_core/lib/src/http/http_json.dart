import 'dart:convert';
import 'dart:typed_data';

import 'package:shelf/shelf.dart' as shelf;

import '../errors/domain_errors.dart';
import '../fulfillment/json_readers.dart';
import '../security/url_policy.dart';

const int defaultMaxJsonRequestBytes = 1024 * 1024;
final RegExp _strictNonNegativeIntPattern = RegExp(r'^\d+$');

/// Builds a JSON `shelf.Response` with `no-store` caching.
shelf.Response jsonResponse(
  int statusCode,
  Object? body, {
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

/// Reads raw request bytes with a strict [maxBytes] limit using [BytesBuilder].
Future<Uint8List> readBoundedBytes(
  shelf.Request request, {
  int maxBytes = defaultMaxJsonRequestBytes,
}) async {
  final declaredLength = request.contentLength;
  if (declaredLength != null && declaredLength > maxBytes) {
    throw ValidationError('Request body exceeds $maxBytes bytes.');
  }
  final builder = BytesBuilder(copy: false);
  await for (final chunk in request.read()) {
    if (builder.length + chunk.length > maxBytes) {
      throw ValidationError('Request body exceeds $maxBytes bytes.');
    }
    builder.add(chunk);
  }
  return builder.takeBytes();
}

/// Reads a bounded JSON object body from [request].
///
/// Allows an empty body when [allowEmpty] is `true`, returning an empty map.
Future<Map<String, Object?>> readJsonObject(
  shelf.Request request, {
  int maxBytes = defaultMaxJsonRequestBytes,
  bool allowEmpty = false,
}) async {
  final bytes = await readBoundedBytes(request, maxBytes: maxBytes);
  if (bytes.isEmpty) {
    if (allowEmpty) {
      return const <String, Object?>{};
    }
    throw const ValidationError('Request body must be a JSON object.');
  }
  final String text;
  try {
    text = utf8.decode(bytes);
  } on FormatException {
    throw const ValidationError('Request body is not valid UTF-8.');
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(text);
  } on FormatException {
    throw const ValidationError('Request body is not valid JSON.');
  }
  if (decoded is! Map) {
    throw const ValidationError('Request body must be a JSON object.');
  }
  return stringKeyMap(decoded);
}

/// Decodes a percent-encoded route parameter, rejecting malformed encoding,
/// blank values, and control characters with [ValidationError].
String decodeRouteParam(String raw, String name) {
  final String decoded;
  try {
    decoded = Uri.decodeComponent(raw);
  } on ArgumentError {
    throw ValidationError('Invalid "$name" path parameter.');
  } on FormatException {
    throw ValidationError('Invalid "$name" path parameter.');
  }
  final trimmed = decoded.trim();
  if (trimmed.isEmpty || containsControlCharacters(trimmed)) {
    throw ValidationError('Invalid "$name" path parameter.');
  }
  return trimmed;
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

/// Parses an optional non-negative integer query parameter constrained by [min]
/// and optional [max], falling back to [defaultValue] when absent or empty.
int parseBoundedIntQueryParam(
  Map<String, String> query,
  String name, {
  required int defaultValue,
  required int min,
  int? max,
}) {
  final raw = query[name];
  if (raw == null || raw.isEmpty) {
    return defaultValue;
  }
  final parsed = _strictNonNegativeIntPattern.hasMatch(raw)
      ? int.tryParse(raw)
      : null;
  if (parsed == null || parsed < min || (max != null && parsed > max)) {
    final range = max != null ? 'between $min and $max' : '>= $min';
    throw ValidationError('Query parameter "$name" must be an integer $range.');
  }
  return parsed;
}

/// Extracts a list query parameter supporting both repeated (`?ids=a&ids=b`)
/// and comma-separated (`?ids=a,b`) forms.
List<String> readListQueryParameter(shelf.Request request, String name) {
  final values = request.requestedUri.queryParametersAll[name];
  if (values == null || values.isEmpty) {
    return const <String>[];
  }
  final result = <String>[];
  for (final raw in values) {
    for (final segment in raw.split(',')) {
      final trimmed = segment.trim();
      if (trimmed.isNotEmpty) {
        result.add(trimmed);
      }
    }
  }
  return result;
}
