import 'dart:convert';

import 'package:shelf/shelf.dart' as shelf;

import '../errors/domain_errors.dart';
import '../security/secret_redactor.dart';

/// Converts [error] into a sanitized JSON `shelf.Response` with `no-store`
/// caching, redacting secrets when [redactor] is supplied.
shelf.Response domainErrorToResponse(
  DomainError error, {
  SecretRedactor? redactor,
}) {
  final safeMessage = redactor != null
      ? redactor.redactString(error.message)
      : error.message;
  final payload = jsonEncode(<String, Object?>{
    'error': <String, Object?>{'code': error.code, 'message': safeMessage},
  });
  final headers = <String, String>{
    'content-type': 'application/json; charset=utf-8',
    'cache-control': 'no-store',
  };
  if (error is RateLimitError) {
    final duration = error.retryAfter;
    if (duration != null) {
      final seconds = duration.isNegative
          ? 0
          : (duration.inMilliseconds + 999) ~/ 1000;
      headers['retry-after'] = '$seconds';
    }
  }
  return shelf.Response(error.statusCode, body: payload, headers: headers);
}

/// Shelf response conversion helper for [DomainError].
extension DomainErrorShelfResponse on DomainError {
  /// Converts this error into a JSON `shelf.Response` with `no-store` caching.
  shelf.Response toShelfResponse({SecretRedactor? redactor}) =>
      domainErrorToResponse(this, redactor: redactor);
}
