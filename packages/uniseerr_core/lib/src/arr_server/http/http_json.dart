import 'dart:convert';
import 'dart:typed_data';

import 'package:shelf/shelf.dart' as shelf;

import '../../errors/domain_errors.dart';
import '../../security/url_policy.dart';

const int defaultMaxJsonRequestBytes = 1024 * 1024;

/// Builds a JSON `shelf.Response` with `no-store` caching.
shelf.Response jsonResponse(int statusCode, Object? body) {
  return shelf.Response(
    statusCode,
    body: jsonEncode(body),
    headers: const <String, String>{
      'content-type': 'application/json; charset=utf-8',
      'cache-control': 'no-store',
    },
  );
}

/// Reads a bounded JSON object body from [request].
///
/// Allows an empty body when [allowEmpty] is `true`, returning an empty map.
Future<Map<String, Object?>> readJsonObject(
  shelf.Request request, {
  int maxBytes = defaultMaxJsonRequestBytes,
  bool allowEmpty = false,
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
  final bytes = builder.takeBytes();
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
  return <String, Object?>{
    for (final entry in decoded.entries)
      if (entry.key is String) entry.key as String: entry.value,
  };
}

/// Decodes a percent-encoded route parameter, rejecting malformed encoding,
/// empty values, and control characters with [ValidationError].
String decodeRouteParam(String raw, String name) {
  final String decoded;
  try {
    decoded = Uri.decodeComponent(raw);
  } on ArgumentError {
    throw ValidationError('Invalid "$name" path parameter.');
  }
  final trimmed = decoded.trim();
  if (trimmed.isEmpty || containsControlCharacters(trimmed)) {
    throw ValidationError('Invalid "$name" path parameter.');
  }
  return trimmed;
}
