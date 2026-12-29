import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import '../errors/domain_errors.dart';
import 'url_policy.dart';

/// Opens a raw TCP socket to an already-validated [InternetAddress].
/// Injectable for deterministic testing without bypassing IP validation.
typedef SocketConnector = Future<Socket> Function(
  InternetAddress address,
  int port, {
  Duration? timeout,
});

/// Default upper bound for buffered outbound request bodies (32 MiB).
const int maxBufferedRequestBodyBytes = 32 * 1024 * 1024;

const Set<String> _crossOriginSensitiveHeaders = <String>{
  'authorization',
  'proxy-authorization',
  'cookie',
  'x-api-key',
};

const Set<String> _hopByHopManagedHeaders = <String>{
  'host',
  'content-length',
  'transfer-encoding',
  'connection',
};

final RegExp _nextCookiePairPattern = RegExp(
  r"^[ \t]*[A-Za-z0-9!#$%&'*+.^_`|~-]+=",
);
final RegExp _expiresWeekdayPrefixPattern = RegExp(
  r';[ \t]*expires[ \t]*=[ \t]*(?:mon|tue|wed|thu|fri|sat|sun|[a-z]+day)[ \t]*$',
  caseSensitive: false,
);

/// `http.StreamedResponse` subtype preserving raw multi-value response headers
/// (for example multiple `Set-Cookie` headers with comma-formatted `Expires`
/// attributes).
final class MultiHeaderStreamedResponse extends http.StreamedResponse {
  MultiHeaderStreamedResponse(
    super.stream,
    super.statusCode, {
    required this.rawHeaders,
    super.contentLength,
    super.request,
    super.headers,
    super.isRedirect,
    super.persistentConnection,
    super.reasonPhrase,
  });

  /// Raw multi-value headers keyed by lowercase header name.
  final Map<String, List<String>> rawHeaders;
}

/// Resolved hop transition emitted by [resolveHttpRedirect].
@immutable
final class ResolvedHttpRedirect {
  const ResolvedHttpRedirect({
    required this.nextUri,
    required this.nextMethod,
    required this.stripBody,
    required this.crossedOrigin,
  });

  final Uri nextUri;
  final String nextMethod;
  final bool stripBody;
  final bool crossedOrigin;
}

/// Returns the remaining duration until [deadline], falling back to [fallback]
/// when [deadline] is `null`, or throwing [UpstreamError] once expired.
Duration remainingDeadlineDuration(
  DateTime? deadline,
  Duration fallback, {
  String timeoutMessage = 'Outbound request timed out.',
}) {
  if (deadline == null) {
    return fallback;
  }
  final remaining = deadline.difference(DateTime.now());
  if (remaining <= Duration.zero) {
    throw UpstreamError(timeoutMessage);
  }
  return remaining;
}

/// Extracts lowercase single-value and raw multi-value header maps from
/// [ioHeaders].
({Map<String, String> headers, Map<String, List<String>> rawHeaders})
extractHttpHeaders(HttpHeaders ioHeaders) {
  final headers = <String, String>{};
  final rawHeaders = <String, List<String>>{};
  ioHeaders.forEach((name, values) {
    final lowerName = name.toLowerCase();
    headers[lowerName] = values.join(', ');
    rawHeaders[lowerName] = List<String>.unmodifiable(values);
  });
  return (headers: headers, rawHeaders: rawHeaders);
}

/// Aborts [ioRequest] while suppressing secondary completion errors.
void abortHttpClientRequest(HttpClientRequest ioRequest) {
  ioRequest.done.ignore();
  ioRequest.abort();
}

/// Opens [client] for [method]/[uri] bounded by [deadline], aborting late
/// requests if the open times out.
Future<HttpClientRequest> openBoundedHttpRequest(
  HttpClient client,
  String method,
  Uri uri, {
  required DateTime deadline,
  required String timeoutMessage,
}) async {
  final remaining = remainingDeadlineDuration(
    deadline,
    Duration.zero,
    timeoutMessage: timeoutMessage,
  );
  final openFuture = client.openUrl(method, uri);
  try {
    return await openFuture.timeout(remaining);
  } on TimeoutException {
    unawaited(openFuture.then(abortHttpClientRequest, onError: (Object _) {}));
    throw UpstreamError(timeoutMessage);
  }
}

/// Closes [ioRequest] bounded by [deadline], aborting on timeout.
Future<HttpClientResponse> closeBoundedHttpRequest(
  HttpClientRequest ioRequest, {
  required DateTime deadline,
  required String timeoutMessage,
}) async {
  final remaining = deadline.difference(DateTime.now());
  if (remaining <= Duration.zero) {
    abortHttpClientRequest(ioRequest);
    throw UpstreamError(timeoutMessage);
  }
  try {
    return await ioRequest.close().timeout(remaining);
  } on TimeoutException {
    abortHttpClientRequest(ioRequest);
    throw UpstreamError(timeoutMessage);
  }
}

/// Clears auto-populated headers on [ioRequest], preserves any existing
/// `Proxy-Authorization` header unless overridden in [headers], applies `Host`
/// (bracketing IPv6 literals) and port, copies non-hop-by-hop [headers], and
/// reapplies [persistentConnection].
void applyManagedRequestHeaders(
  HttpClientRequest ioRequest,
  Uri uri,
  Map<String, String> headers, {
  required bool persistentConnection,
}) {
  final existingProxyAuthorization =
      ioRequest.headers[HttpHeaders.proxyAuthorizationHeader];
  final preservedProxyAuthorization = existingProxyAuthorization == null
      ? null
      : List<String>.of(existingProxyAuthorization);
  final callerProvidesProxyAuthorization = headers.keys.any(
    (key) => key.toLowerCase() == HttpHeaders.proxyAuthorizationHeader,
  );

  ioRequest.headers.clear();
  ioRequest.headers.host = uri.host.contains(':') && !uri.host.startsWith('[')
      ? '[${uri.host}]'
      : uri.host;
  ioRequest.headers.port = uri.port;
  for (final entry in headers.entries) {
    if (_hopByHopManagedHeaders.contains(entry.key.toLowerCase())) {
      continue;
    }
    ioRequest.headers.set(entry.key, entry.value);
  }
  if (!callerProvidesProxyAuthorization &&
      preservedProxyAuthorization != null) {
    for (final value in preservedProxyAuthorization) {
      ioRequest.headers.add(HttpHeaders.proxyAuthorizationHeader, value);
    }
  }
  ioRequest.persistentConnection = persistentConnection;
}

/// Cancels and drains [stream] best-effort without throwing.
Future<void> discardResponseStream(Stream<List<int>> stream) async {
  try {
    await stream
        .listen((_) {}, onError: (Object _) {}, cancelOnError: true)
        .cancel();
  } on Object {
    // Ignore cancellation errors on discarded responses.
  }
}

/// Buffers [request]'s body up to [maxBytes] before [deadline].
Future<Uint8List> readBoundedRequestBody(
  http.BaseRequest request, {
  required DateTime deadline,
  int maxBytes = maxBufferedRequestBodyBytes,
  String timeoutMessage = 'Outbound request timed out.',
  String sizeLimitMessage = 'Outbound request body exceeds size limit.',
}) async {
  final declaredLength = request.contentLength;
  if (declaredLength != null && declaredLength > maxBytes) {
    throw ValidationError(sizeLimitMessage);
  }
  final builder = BytesBuilder(copy: false);
  final iterator = StreamIterator<List<int>>(request.finalize());
  try {
    while (true) {
      final remaining = remainingDeadlineDuration(
        deadline,
        Duration.zero,
        timeoutMessage: timeoutMessage,
      );
      final bool hasNext;
      try {
        hasNext = await iterator.moveNext().timeout(remaining);
      } on TimeoutException {
        throw UpstreamError(timeoutMessage);
      }
      if (!hasNext) {
        break;
      }
      if (DateTime.now().isAfter(deadline)) {
        throw UpstreamError(timeoutMessage);
      }
      final chunk = iterator.current;
      if (builder.length + chunk.length > maxBytes) {
        throw ValidationError(sizeLimitMessage);
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  } finally {
    try {
      await iterator.cancel();
    } on Object {
      // Ignore cancellation errors on aborted request streams.
    }
  }
}

/// Streams chunks from [source] while enforcing [maxBytes] and [deadline].
Stream<List<int>> readBoundedStream(
  Stream<List<int>> source, {
  required int maxBytes,
  required DateTime deadline,
  String timeoutMessage = 'Upstream response timed out.',
}) async* {
  var totalBytes = 0;
  final iterator = StreamIterator<List<int>>(source);
  try {
    while (true) {
      final remaining = remainingDeadlineDuration(
        deadline,
        Duration.zero,
        timeoutMessage: timeoutMessage,
      );
      final bool hasNext;
      try {
        hasNext = await iterator.moveNext().timeout(remaining);
      } on TimeoutException {
        throw UpstreamError(timeoutMessage);
      }
      if (!hasNext) {
        break;
      }
      if (DateTime.now().isAfter(deadline)) {
        throw UpstreamError(timeoutMessage);
      }
      final chunk = iterator.current;
      totalBytes += chunk.length;
      if (totalBytes > maxBytes) {
        throw UpstreamError(
          'Response exceeded maximum allowed size of $maxBytes bytes.',
          code: 'response_size_exceeded',
        );
      }
      yield chunk;
    }
  } finally {
    try {
      await iterator.cancel();
    } on Object {
      // Ignore cancellation errors so timeout/size-limit errors propagate.
    }
  }
}

/// Reads [stream] into memory while enforcing [maxBytes] and [deadline].
Future<Uint8List> readBoundedResponseBytes(
  Stream<List<int>> stream, {
  required int maxBytes,
  required DateTime deadline,
  String timeoutMessage = 'Upstream response timed out.',
}) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in readBoundedStream(
    stream,
    maxBytes: maxBytes,
    deadline: deadline,
    timeoutMessage: timeoutMessage,
  )) {
    builder.add(chunk);
  }
  return builder.takeBytes();
}

/// Enforces [maxResponseBytes] and [deadline] on [response], rejecting
/// oversized declared `Content-Length` headers upfront and capping streamed
/// chunks.
Stream<List<int>> enforceResponseLimits(
  HttpClientResponse response, {
  required int maxResponseBytes,
  required DateTime deadline,
  required int? declaredContentLength,
}) {
  if (declaredContentLength != null &&
      declaredContentLength > maxResponseBytes) {
    unawaited(discardResponseStream(response));
    throw UpstreamError(
      'Response exceeded maximum allowed size of $maxResponseBytes bytes.',
      code: 'response_size_exceeded',
    );
  }

  return readBoundedStream(
    response,
    maxBytes: maxResponseBytes,
    deadline: deadline,
  );
}

/// Builds a capped [MultiHeaderStreamedResponse] preserving raw multi-value
/// headers from [ioResponse].
MultiHeaderStreamedResponse buildCappedStreamedResponse(
  HttpClientResponse ioResponse, {
  required http.BaseRequest request,
  required int maxResponseBytes,
  required DateTime deadline,
  required bool persistentConnection,
}) {
  final declaredLength = ioResponse.contentLength >= 0
      ? ioResponse.contentLength
      : null;
  final cappedStream = enforceResponseLimits(
    ioResponse,
    maxResponseBytes: maxResponseBytes,
    deadline: deadline,
    declaredContentLength: declaredLength,
  );
  final extracted = extractHttpHeaders(ioResponse.headers);
  return MultiHeaderStreamedResponse(
    cappedStream,
    ioResponse.statusCode,
    rawHeaders: extracted.rawHeaders,
    contentLength: declaredLength,
    request: request,
    headers: extracted.headers,
    isRedirect: ioResponse.isRedirect,
    persistentConnection: persistentConnection,
    reasonPhrase: ioResponse.reasonPhrase,
  );
}

/// Default TCP socket connector wrapping [Socket.connect].
Future<Socket> defaultSocketConnector(
  InternetAddress address,
  int port, {
  Duration? timeout,
}) {
  return Socket.connect(address, port, timeout: timeout);
}

/// Creates a cancellable [ConnectionTask] pinned to already-validated IP
/// [candidates], wrapping with TLS when [useTls] is `true`.
ConnectionTask<Socket> createPinnedSocketConnection({
  required List<InternetAddress> candidates,
  required int port,
  required bool useTls,
  required String tlsHost,
  required Duration Function() remainingTimeout,
  SocketConnector? socketConnector,
  String cancelMessage = 'Connection cancelled.',
  String exhaustedMessage = 'Unable to connect to any resolved address.',
}) {
  final connector = socketConnector ?? defaultSocketConnector;
  var cancelled = false;
  Socket? activeSocket;

  Future<Socket> connect() async {
    Object? lastError;
    for (final address in candidates) {
      if (cancelled) {
        throw SocketException(cancelMessage);
      }
      final connectTimeout = remainingTimeout();
      final Socket rawSocket;
      try {
        rawSocket = await connector(address, port, timeout: connectTimeout);
      } on SocketException catch (error) {
        lastError = error;
        continue;
      } on TimeoutException catch (error) {
        lastError = error;
        continue;
      }
      if (cancelled) {
        rawSocket.destroy();
        throw SocketException(cancelMessage);
      }
      activeSocket = rawSocket;
      if (useTls) {
        final SecureSocket secureSocket;
        try {
          secureSocket = await SecureSocket.secure(
            rawSocket,
            host: tlsHost,
          ).timeout(remainingTimeout());
        } catch (_) {
          rawSocket.destroy();
          rethrow;
        }
        if (cancelled) {
          secureSocket.destroy();
          throw SocketException(cancelMessage);
        }
        activeSocket = secureSocket;
        return secureSocket;
      }
      return rawSocket;
    }
    if (lastError != null) {
      throw lastError;
    }
    throw SocketException(exhaustedMessage);
  }

  return ConnectionTask.fromSocket(connect(), () {
    cancelled = true;
    activeSocket?.destroy();
  });
}

/// Validates a redirect [location] relative to [currentUri], strips sensitive
/// headers on cross-origin hops, and rewrites method/body for `301`/`302`/
/// `303` transitions.
ResolvedHttpRedirect resolveHttpRedirect({
  required int statusCode,
  required Uri currentUri,
  required String location,
  required String currentMethod,
  required Map<String, String> headers,
  required Uri Function(String resolvedUrl) validateTarget,
}) {
  if (_containsUnsafeRedirectCharacters(location)) {
    throw const ForbiddenError('Redirect location is malformed.');
  }

  final Uri resolvedTarget;
  try {
    resolvedTarget = currentUri.resolve(location);
  } on FormatException {
    throw const ForbiddenError('Redirect location is malformed.');
  }

  final nextUri = validateTarget(resolvedTarget.toString());
  final currentOrigin = normalizeOrigin(currentUri.toString());
  final nextOrigin = normalizeOrigin(nextUri.toString());
  final crossedOrigin =
      currentOrigin == null ||
      nextOrigin == null ||
      currentOrigin != nextOrigin;
  if (crossedOrigin) {
    headers.removeWhere(
      (key, _) => _crossOriginSensitiveHeaders.contains(key.toLowerCase()),
    );
  }

  var nextMethod = currentMethod;
  var stripBody = false;
  if ((statusCode == HttpStatus.movedPermanently ||
          statusCode == HttpStatus.found ||
          statusCode == HttpStatus.seeOther) &&
      currentMethod != 'GET' &&
      currentMethod != 'HEAD') {
    nextMethod = 'GET';
    stripBody = true;
    headers.removeWhere((key, _) {
      final lower = key.toLowerCase();
      return lower == 'content-type' ||
          lower == 'content-length' ||
          lower == 'content-encoding';
    });
  }

  return ResolvedHttpRedirect(
    nextUri: nextUri,
    nextMethod: nextMethod,
    stripBody: stripBody,
    crossedOrigin: crossedOrigin,
  );
}

bool _containsUnsafeRedirectCharacters(String value) =>
    value.isEmpty || value.contains(r'\') || containsControlCharacters(value);

/// Splits a comma-joined HTTP `Set-Cookie` header value into individual cookie
/// strings without breaking quoted values or comma-containing `Expires=` dates.
List<String> splitSetCookieHeader(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    return const <String>[];
  }
  final result = <String>[];
  var start = 0;
  var inQuotes = false;
  var escaped = false;
  for (var index = 0; index < trimmed.length; index++) {
    final code = trimmed.codeUnitAt(index);
    if (inQuotes) {
      if (escaped) {
        escaped = false;
      } else if (code == 0x5c /* \ */ ) {
        escaped = true;
      } else if (code == 0x22 /* " */ ) {
        inQuotes = false;
      }
      continue;
    }
    if (code == 0x22 /* " */ ) {
      inQuotes = true;
      continue;
    }
    if (code != 0x2c /* , */ ) {
      continue;
    }
    final beforeComma = trimmed.substring(start, index);
    if (_expiresWeekdayPrefixPattern.hasMatch(beforeComma)) {
      continue;
    }
    final afterComma = trimmed.substring(index + 1);
    if (_nextCookiePairPattern.hasMatch(afterComma)) {
      final candidate = beforeComma.trim();
      if (candidate.isNotEmpty) {
        result.add(candidate);
      }
      start = index + 1;
    }
  }
  final tail = trimmed.substring(start).trim();
  if (tail.isNotEmpty) {
    result.add(tail);
  }
  return result;
}

/// Extracts individual `Set-Cookie` headers from [streamed], preserving raw
/// multi-value headers when available and safely splitting comma-joined headers
/// for non-[MultiHeaderStreamedResponse] clients.
List<String> extractSetCookieHeaders(http.StreamedResponse streamed) {
  if (streamed is MultiHeaderStreamedResponse) {
    final rawValues = <String>[];
    for (final entry in streamed.rawHeaders.entries) {
      if (entry.key.toLowerCase() == 'set-cookie') {
        rawValues.addAll(entry.value);
      }
    }
    if (rawValues.isNotEmpty) {
      return rawValues;
    }
  }
  final values = <String>[];
  for (final entry in streamed.headers.entries) {
    if (entry.key.toLowerCase() == 'set-cookie' && entry.value.isNotEmpty) {
      values.addAll(splitSetCookieHeader(entry.value));
    }
  }
  return values;
}
