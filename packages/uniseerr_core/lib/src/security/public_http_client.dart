import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:http/http.dart' as http;

import '../errors/domain_errors.dart';
import 'http_io_helpers.dart';
import 'url_policy.dart';

export 'http_io_helpers.dart'
    show
        MultiHeaderStreamedResponse,
        SocketConnector,
        maxBufferedRequestBodyBytes;

/// Resolves a hostname to IP addresses. Injectable for deterministic testing.
typedef DnsLookup = Future<List<InternetAddress>> Function(String host);

const Set<int> _redirectStatusCodes = <int>{301, 302, 303, 307, 308};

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
       _socketConnector = socketConnector ?? defaultSocketConnector {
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

  Duration _remainingTimeout() => remainingDeadlineDuration(
    Zone.current[_deadlineZoneKey] as DateTime?,
    timeout,
  );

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
      final ioRequest = await openBoundedHttpRequest(
        _httpClient,
        currentMethod,
        currentUri,
        deadline: deadline,
        timeoutMessage: 'Outbound request timed out.',
      );
      try {
        ioRequest.followRedirects = false;
        applyManagedRequestHeaders(
          ioRequest,
          currentUri,
          currentHeaders,
          persistentConnection: false,
        );
        if (bodyBytes != null && bodyBytes.isNotEmpty) {
          ioRequest.contentLength = bodyBytes.length;
          ioRequest.add(bodyBytes);
        } else {
          ioRequest.contentLength = 0;
        }
      } catch (_) {
        abortHttpClientRequest(ioRequest);
        rethrow;
      }

      final ioResponse = await closeBoundedHttpRequest(
        ioRequest,
        deadline: deadline,
        timeoutMessage: 'Outbound request timed out.',
      );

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

      return buildCappedStreamedResponse(
        ioResponse,
        request: request,
        maxResponseBytes: maxResponseBytes,
        deadline: deadline,
        persistentConnection: false,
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
    final ioRequest = await openBoundedHttpRequest(
      _httpClient,
      request.method,
      request.url,
      deadline: deadline,
      timeoutMessage: 'Upstream request timed out.',
    );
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

      final streamRemaining = remainingDeadlineDuration(
        deadline,
        Duration.zero,
        timeoutMessage: 'Upstream request timed out.',
      );
      try {
        await ioRequest.addStream(request.finalize()).timeout(streamRemaining);
      } on TimeoutException {
        throw const UpstreamError('Upstream request timed out.');
      }
    } catch (_) {
      abortHttpClientRequest(ioRequest);
      rethrow;
    }

    final ioResponse = await closeBoundedHttpRequest(
      ioRequest,
      deadline: deadline,
      timeoutMessage: 'Upstream request timed out.',
    );
    return buildCappedStreamedResponse(
      ioResponse,
      request: request,
      maxResponseBytes: maxResponseBytes,
      deadline: deadline,
      persistentConnection: request.persistentConnection,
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
