import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import '../errors/domain_errors.dart';
import 'url_policy.dart';

/// Resolves a hostname to IP addresses. Injectable for deterministic testing.
typedef DnsLookup = Future<List<InternetAddress>> Function(String host);

/// Opens a raw TCP socket to an already-validated [InternetAddress].
/// Injectable for deterministic testing without bypassing IP validation.
typedef SocketConnector = Future<Socket> Function(
  InternetAddress address,
  int port, {
  Duration? timeout,
});

/// Default upper bound for buffered outbound request bodies (32 MiB).
const int maxBufferedRequestBodyBytes = 32 * 1024 * 1024;

const Set<int> _redirectStatusCodes = <int>{301, 302, 303, 307, 308};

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
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        throw UpstreamError(timeoutMessage);
      }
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

/// Reads [stream] into memory while enforcing [maxBytes] and [deadline].
Future<Uint8List> readBoundedResponseBytes(
  Stream<List<int>> stream, {
  required int maxBytes,
  required DateTime deadline,
  String timeoutMessage = 'Upstream response timed out.',
}) async {
  final builder = BytesBuilder(copy: false);
  var totalBytes = 0;
  final iterator = StreamIterator<List<int>>(stream);
  try {
    while (true) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        throw UpstreamError(timeoutMessage);
      }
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
        );
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  } finally {
    try {
      await iterator.cancel();
    } on Object {
      // Ignore cancellation errors so timeout/size-limit errors propagate.
    }
  }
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
  final connector = socketConnector ?? _defaultSocketConnector;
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

bool _containsUnsafeRedirectCharacters(String value) {
  if (value.isEmpty ||
      value.contains(r'\') ||
      containsControlCharacters(value)) {
    return true;
  }
  return false;
}

Future<Socket> _defaultSocketConnector(
  InternetAddress address,
  int port, {
  Duration? timeout,
}) {
  return Socket.connect(address, port, timeout: timeout);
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

  return _readCappedChunks(
    response,
    maxResponseBytes: maxResponseBytes,
    deadline: deadline,
  );
}

Stream<List<int>> _readCappedChunks(
  HttpClientResponse response, {
  required int maxResponseBytes,
  required DateTime deadline,
}) async* {
  var totalBytes = 0;
  final iterator = StreamIterator<List<int>>(response);
  try {
    while (true) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        throw const UpstreamError('Upstream response timed out.');
      }
      final bool hasNext;
      try {
        hasNext = await iterator.moveNext().timeout(remaining);
      } on TimeoutException {
        throw const UpstreamError('Upstream response timed out.');
      }
      if (!hasNext) {
        break;
      }
      if (DateTime.now().isAfter(deadline)) {
        throw const UpstreamError('Upstream response timed out.');
      }
      final chunk = iterator.current;
      totalBytes += chunk.length;
      if (totalBytes > maxResponseBytes) {
        throw UpstreamError(
          'Response exceeded maximum allowed size of $maxResponseBytes bytes.',
          code: 'response_size_exceeded',
        );
      }
      yield chunk;
    }
  } finally {
    try {
      await iterator.cancel();
    } on Object {
      // Ignore cancellation errors on aborted response streams.
    }
  }
}

/// Fail-closed SSRF-hardened HTTP client for outbound calls to public hosts.
///
/// Pins every connection to a DNS-resolved IP address verified by
/// [isPublicIpAddress], preserves TLS SNI and certificate hostname verification
/// via `SecureSocket.secure`, follows redirects manually while re-validating
/// every hop, strips sensitive headers on cross-origin redirects, disables
/// persistent cookies and environment proxies, and enforces a streaming byte
/// cap and per-request timeout.
class PublicHttpClient extends http.BaseClient {
  PublicHttpClient({
    this.httpsOnly = false,
    this.allowedHosts,
    this.exactHostOnly = false,
    this.maxRedirects = 5,
    this.maxResponseBytes = 10 * 1024 * 1024,
    this.timeout = const Duration(seconds: 30),
    DnsLookup? dnsLookup,
    SocketConnector? socketConnector,
  }) : _dnsLookup = dnsLookup ?? InternetAddress.lookup,
       _socketConnector = socketConnector ?? _defaultSocketConnector {
    if (maxRedirects < 0) {
      throw ArgumentError.value(maxRedirects, 'maxRedirects', 'Must be >= 0.');
    }
    if (maxResponseBytes <= 0) {
      throw ArgumentError.value(
        maxResponseBytes,
        'maxResponseBytes',
        'Must be > 0.',
      );
    }
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout', 'Must be > Duration.zero.');
    }

    _httpClient = HttpClient();
    _httpClient.autoUncompress = true;
    _httpClient.connectionTimeout = timeout;
    _httpClient.idleTimeout = Duration.zero;
    _httpClient.userAgent = null;
    _httpClient.findProxy = (_) => 'DIRECT';
    _httpClient.connectionFactory = _createPinnedConnection;
  }

  final bool httpsOnly;
  final Set<String>? allowedHosts;
  final bool exactHostOnly;
  final int maxRedirects;
  final int maxResponseBytes;
  final Duration timeout;

  final DnsLookup _dnsLookup;
  final SocketConnector _socketConnector;
  late final HttpClient _httpClient;
  bool _closed = false;

  /// Shared address validation for Dart and native provider connections.
  Future<InternetAddress> resolvePublicAddress(Uri url) async {
    return (await resolvePublicAddresses(url)).first;
  }

  /// Resolves and validates every public address for [url].
  Future<List<InternetAddress>> resolvePublicAddresses(Uri url) async {
    final host = url.host;
    if (host.isEmpty) {
      throw const ForbiddenError('Request URL is missing a host.');
    }

    final literalAddress = parseIpAddress(host);
    final List<InternetAddress> resolved;
    if (literalAddress != null) {
      resolved = <InternetAddress>[literalAddress];
    } else {
      resolved = await _dnsLookup(host);
    }

    if (resolved.isEmpty) {
      throw ForbiddenError('DNS lookup returned no addresses for "$host".');
    }

    for (final address in resolved) {
      if (!isPublicIpAddress(address)) {
        throw ForbiddenError(
          'Outbound connection to non-public address is blocked for "$host".',
        );
      }
    }

    return resolved.map(unwrapIpv4MappedAddress).toList(growable: false);
  }

  static final Object _deadlineZoneKey = Object();
  static const int maxBufferedRequestBodyBytes = 32 * 1024 * 1024;

  Duration _remainingTimeout() {
    final deadline = Zone.current[_deadlineZoneKey] as DateTime?;
    if (deadline == null) {
      return timeout;
    }
    final remaining = deadline.difference(DateTime.now());
    if (remaining <= Duration.zero) {
      throw const UpstreamError('Outbound request timed out.');
    }
    return remaining;
  }

  Future<ConnectionTask<Socket>> _createPinnedConnection(
    Uri url,
    String? proxyHost,
    int? proxyPort,
  ) async {
    final candidates = await resolvePublicAddresses(url);
    final port = url.hasPort ? url.port : (url.scheme == 'https' ? 443 : 80);
    return createPinnedSocketConnection(
      candidates: candidates,
      port: port,
      useTls: url.scheme.toLowerCase() == 'https',
      tlsHost: url.host,
      remainingTimeout: _remainingTimeout,
      socketConnector: _socketConnector,
    );
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (_closed) {
      throw StateError('PublicHttpClient has already been closed.');
    }

    final initialUri = validatePublicHttpUrl(
      request.url.toString(),
      httpsOnly: httpsOnly,
      allowedHosts: allowedHosts,
      exactHostOnly: exactHostOnly,
    );
    if (initialUri == null) {
      throw const ForbiddenError(
        'Request URL is blocked by outbound HTTP policy.',
      );
    }

    final deadline = DateTime.now().add(timeout);
    return runZoned(
      () => _sendWithDeadline(request, initialUri, deadline),
      zoneValues: <Object, Object>{_deadlineZoneKey: deadline},
    );
  }

  Future<http.StreamedResponse> _sendWithDeadline(
    http.BaseRequest request,
    Uri initialUri,
    DateTime deadline,
  ) async {
    final effectiveMaxRedirects = math.max(
      0,
      math.min(maxRedirects, request.maxRedirects),
    );
    var currentUri = initialUri;
    var currentMethod = request.method.toUpperCase();
    final currentHeaders = Map<String, String>.from(request.headers);
    final initialBody = await readBoundedRequestBody(
      request,
      deadline: deadline,
      maxBytes: maxBufferedRequestBodyBytes,
    );
    List<int>? bodyBytes = initialBody.isEmpty ? null : initialBody;
    var redirectCount = 0;

    while (true) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        throw const UpstreamError('Outbound request timed out.');
      }

      final HttpClientRequest ioRequest;
      final openFuture = _httpClient.openUrl(currentMethod, currentUri);
      try {
        ioRequest = await openFuture.timeout(remaining);
      } on TimeoutException {
        unawaited(
          openFuture.then(abortHttpClientRequest, onError: (Object _) {}),
        );
        throw const UpstreamError('Outbound request timed out.');
      }
      try {
        ioRequest.followRedirects = false;

        final dropBody = bodyBytes == null || bodyBytes.isEmpty;
        applyManagedRequestHeaders(
          ioRequest,
          currentUri,
          currentHeaders,
          persistentConnection: false,
        );
        if (!dropBody) {
          ioRequest.contentLength = bodyBytes.length;
          ioRequest.add(bodyBytes);
        } else {
          ioRequest.contentLength = 0;
        }
      } catch (_) {
        abortHttpClientRequest(ioRequest);
        rethrow;
      }

      final closeRemaining = deadline.difference(DateTime.now());
      if (closeRemaining <= Duration.zero) {
        abortHttpClientRequest(ioRequest);
        throw const UpstreamError('Outbound request timed out.');
      }
      final HttpClientResponse ioResponse;
      try {
        ioResponse = await ioRequest.close().timeout(closeRemaining);
      } on TimeoutException {
        abortHttpClientRequest(ioRequest);
        throw const UpstreamError('Outbound request timed out.');
      }

      final location = ioResponse.headers.value(HttpHeaders.locationHeader);
      if (request.followRedirects &&
          _redirectStatusCodes.contains(ioResponse.statusCode) &&
          location != null &&
          location.isNotEmpty) {
        await discardResponseStream(ioResponse);
        redirectCount += 1;
        if (redirectCount > effectiveMaxRedirects) {
          throw const UpstreamError('Too many redirects.');
        }
        final redirect = resolveHttpRedirect(
          statusCode: ioResponse.statusCode,
          currentUri: currentUri,
          location: location,
          currentMethod: currentMethod,
          headers: currentHeaders,
          validateTarget: (resolvedUrl) {
            final validated = validatePublicHttpUrl(
              resolvedUrl,
              httpsOnly: httpsOnly,
              allowedHosts: allowedHosts,
              exactHostOnly: exactHostOnly,
            );
            if (validated == null) {
              throw const ForbiddenError(
                'Redirect target is blocked by outbound HTTP policy.',
              );
            }
            return validated;
          },
        );
        currentUri = redirect.nextUri;
        currentMethod = redirect.nextMethod;
        if (redirect.stripBody) {
          bodyBytes = null;
        }
        continue;
      }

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
        persistentConnection: false,
        reasonPhrase: ioResponse.reasonPhrase,
      );
    }
  }

  @override
  void close() {
    if (_closed) {
      return;
    }
    _closed = true;
    _httpClient.close(force: true);
  }
}

/// Non-redirecting HTTP client for trusted internal service calls.
///
/// Permits private/loopback addresses for internal homelab services while
/// disabling redirects and persistent cookies and enforcing streaming byte caps
/// and per-request timeouts.
class NoRedirectHttpClient extends http.BaseClient {
  NoRedirectHttpClient({
    this.maxResponseBytes = 10 * 1024 * 1024,
    this.timeout = const Duration(seconds: 30),
    String Function(Uri url)? findProxy,
  }) {
    if (maxResponseBytes <= 0) {
      throw ArgumentError.value(
        maxResponseBytes,
        'maxResponseBytes',
        'Must be > 0.',
      );
    }
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout', 'Must be > Duration.zero.');
    }

    _httpClient = HttpClient()
      ..autoUncompress = true
      ..connectionTimeout = timeout
      ..userAgent = null
      ..findProxy = findProxy ?? (_) => 'DIRECT';
  }

  final int maxResponseBytes;
  final Duration timeout;
  late final HttpClient _httpClient;
  bool _closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (_closed) {
      throw StateError('NoRedirectHttpClient has already been closed.');
    }

    final deadline = DateTime.now().add(timeout);
    final remaining = deadline.difference(DateTime.now());
    if (remaining <= Duration.zero) {
      throw const UpstreamError('Upstream request timed out.');
    }

    final HttpClientRequest ioRequest;
    final openFuture = _httpClient.openUrl(request.method, request.url);
    try {
      ioRequest = await openFuture.timeout(remaining);
    } on TimeoutException {
      unawaited(
        openFuture.then(abortHttpClientRequest, onError: (Object _) {}),
      );
      throw const UpstreamError('Upstream request timed out.');
    }
    try {
      ioRequest.followRedirects = false;

      applyManagedRequestHeaders(
        ioRequest,
        request.url,
        request.headers,
        persistentConnection: request.persistentConnection,
      );
      final requestContentLength = request.contentLength;
      if (requestContentLength != null && requestContentLength >= 0) {
        ioRequest.contentLength = requestContentLength;
      } else {
        // `ioRequest.headers.clear()` resets chunkedTransferEncoding to false.
        ioRequest.contentLength = -1;
        ioRequest.headers.chunkedTransferEncoding = true;
      }

      final streamRemaining = deadline.difference(DateTime.now());
      if (streamRemaining <= Duration.zero) {
        throw const UpstreamError('Upstream request timed out.');
      }
      try {
        await ioRequest.addStream(request.finalize()).timeout(streamRemaining);
      } on TimeoutException {
        throw const UpstreamError('Upstream request timed out.');
      }
    } catch (_) {
      abortHttpClientRequest(ioRequest);
      rethrow;
    }

    final closeRemaining = deadline.difference(DateTime.now());
    if (closeRemaining <= Duration.zero) {
      abortHttpClientRequest(ioRequest);
      throw const UpstreamError('Upstream request timed out.');
    }
    final HttpClientResponse ioResponse;
    try {
      ioResponse = await ioRequest.close().timeout(closeRemaining);
    } on TimeoutException {
      abortHttpClientRequest(ioRequest);
      throw const UpstreamError('Upstream request timed out.');
    }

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
      persistentConnection: ioResponse.persistentConnection,
      reasonPhrase: ioResponse.reasonPhrase,
    );
  }

  @override
  void close() {
    if (_closed) {
      return;
    }
    _closed = true;
    _httpClient.close(force: true);
  }
}
