import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import '../errors/domain_errors.dart';
import '../fulfillment/runner_rpc_models.dart';
import '../security/public_http_client.dart';
import '../security/secret_redactor.dart';
import 'host_policy.dart';

final RegExp _httpMethodPattern = RegExp(r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$");

/// Result returned by [OutboundHttpExecutor.execute].
@immutable
final class OutboundHttpResult {
  const OutboundHttpResult({
    required this.statusCode,
    required this.finalUrl,
    required this.headers,
    required this.bodyBytes,
  });

  final int statusCode;
  final String finalUrl;
  final Map<String, String> headers;
  final Uint8List bodyBytes;
}

/// Streaming result returned by [OutboundHttpExecutor.executeStream].
@immutable
final class OutboundHttpStreamResult {
  const OutboundHttpStreamResult({
    required this.statusCode,
    required this.finalUrl,
    required this.headers,
    required this.contentLength,
    required this.bodyStream,
  });

  final int statusCode;
  final String finalUrl;
  final Map<String, String> headers;
  final int? contentLength;
  final Stream<List<int>> bodyStream;
}

@immutable
final class _StoredCookie {
  const _StoredCookie({
    required this.value,
    required this.secure,
    this.expiresAt,
  });

  final String value;
  final bool secure;
  final DateTime? expiresAt;
}

/// Host-scoped in-memory cookie jar isolated to a single extension instance.
final class ExtensionCookieJar {
  static const int maxHosts = 64;
  static const int maxCookiesPerHost = 64;
  static const int maxCookieValueBytes = 4096;
  static const int maxCookieAgeSeconds = 10 * 365 * 24 * 60 * 60;

  final Map<String, Map<String, _StoredCookie>> _cookiesByHost =
      <String, Map<String, _StoredCookie>>{};

  void _purgeExpiredForHost(
    Map<String, _StoredCookie> cookies,
    DateTime effectiveNow,
  ) {
    cookies.removeWhere((_, stored) {
      final expiresAt = stored.expiresAt;
      return expiresAt != null && !expiresAt.isAfter(effectiveNow);
    });
  }

  void _purgeExpiredCookies(DateTime effectiveNow) {
    final emptyHosts = <String>[];
    for (final entry in _cookiesByHost.entries) {
      _purgeExpiredForHost(entry.value, effectiveNow);
      if (entry.value.isEmpty) {
        emptyHosts.add(entry.key);
      }
    }
    for (final host in emptyHosts) {
      _cookiesByHost.remove(host);
    }
  }

  /// Returns a `Cookie` header value for [host], or `null` when empty.
  String? headerForHost(String host, {bool isHttps = false, DateTime? now}) {
    final normalizedHost = host.trim().toLowerCase();
    final cookies = _cookiesByHost[normalizedHost];
    if (cookies == null || cookies.isEmpty) {
      return null;
    }
    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final expiredNames = <String>[];
    final pairs = <String>[];
    for (final entry in cookies.entries) {
      final expiresAt = entry.value.expiresAt;
      if (expiresAt != null && !expiresAt.isAfter(effectiveNow)) {
        expiredNames.add(entry.key);
        continue;
      }
      if (entry.value.secure && !isHttps) {
        continue;
      }
      pairs.add('${entry.key}=${entry.value.value}');
    }
    for (final name in expiredNames) {
      cookies.remove(name);
    }
    if (cookies.isEmpty) {
      _cookiesByHost.remove(normalizedHost);
    }
    if (pairs.isEmpty) {
      return null;
    }
    return pairs.join('; ');
  }

  /// Stores cookies from `Set-Cookie` headers strictly under [host].
  void recordSetCookies(
    String host,
    Iterable<String> setCookieValues, {
    DateTime? now,
  }) {
    final normalizedHost = host.trim().toLowerCase();
    if (normalizedHost.isEmpty || containsControlCharacters(normalizedHost)) {
      return;
    }
    final effectiveNow = (now ?? DateTime.now()).toUtc();
    for (final rawHeader in setCookieValues) {
      if (containsControlCharacters(rawHeader)) {
        continue;
      }
      final segments = rawHeader.split(';');
      final pair = segments.first.trim();
      final equalsIndex = pair.indexOf('=');
      if (equalsIndex <= 0) {
        continue;
      }
      final name = pair.substring(0, equalsIndex).trim();
      final value = pair.substring(equalsIndex + 1).trim();
      final lowerName = name.toLowerCase();
      if (name.isEmpty ||
          name.contains(' ') ||
          name.contains('\t') ||
          name.contains(';') ||
          containsControlCharacters(name) ||
          containsControlCharacters(value) ||
          lowerName == 'expires' ||
          lowerName == 'max-age' ||
          lowerName == 'domain' ||
          lowerName == 'path' ||
          lowerName == 'samesite' ||
          lowerName == 'secure' ||
          lowerName == 'httponly' ||
          value.length > maxCookieValueBytes) {
        continue;
      }
      var isSecure = false;
      DateTime? expiresFromAttribute;
      int? maxAgeSeconds;
      for (var index = 1; index < segments.length; index++) {
        final attribute = segments[index].trim();
        final attrEquals = attribute.indexOf('=');
        if (attrEquals < 0) {
          if (attribute.toLowerCase() == 'secure') {
            isSecure = true;
          }
          continue;
        }
        final attrName = attribute
            .substring(0, attrEquals)
            .trim()
            .toLowerCase();
        final attrValue = attribute.substring(attrEquals + 1).trim();
        if (attrName == 'max-age') {
          final parsedMaxAge = int.tryParse(attrValue);
          if (parsedMaxAge != null) {
            maxAgeSeconds = parsedMaxAge;
          }
        } else if (attrName == 'expires') {
          try {
            expiresFromAttribute = HttpDate.parse(attrValue).toUtc();
          } on FormatException {
            // Ignore malformed Expires attributes per RFC 6265.
          } on HttpException {
            // Ignore malformed Expires attributes per RFC 6265.
          }
        }
      }
      DateTime? expiresAt;
      if (maxAgeSeconds != null) {
        if (maxAgeSeconds <= 0) {
          expiresAt = effectiveNow;
        } else {
          final clampedSeconds = maxAgeSeconds > maxCookieAgeSeconds
              ? maxCookieAgeSeconds
              : maxAgeSeconds;
          expiresAt = effectiveNow.add(Duration(seconds: clampedSeconds));
        }
      } else {
        expiresAt = expiresFromAttribute;
      }
      if (expiresAt != null && !expiresAt.isAfter(effectiveNow)) {
        final existing = _cookiesByHost[normalizedHost];
        existing?.remove(name);
        if (existing != null && existing.isEmpty) {
          _cookiesByHost.remove(normalizedHost);
        }
        continue;
      }
      final stored = _StoredCookie(
        value: value,
        secure: isSecure,
        expiresAt: expiresAt,
      );
      final hostCookies = _cookiesByHost[normalizedHost];
      if (hostCookies == null) {
        if (_cookiesByHost.length >= maxHosts) {
          _purgeExpiredCookies(effectiveNow);
          if (_cookiesByHost.length >= maxHosts) {
            _cookiesByHost.remove(_cookiesByHost.keys.first);
          }
        }
        _cookiesByHost[normalizedHost] = <String, _StoredCookie>{name: stored};
        continue;
      }
      if (!hostCookies.containsKey(name) &&
          hostCookies.length >= maxCookiesPerHost) {
        _purgeExpiredForHost(hostCookies, effectiveNow);
        if (hostCookies.length >= maxCookiesPerHost) {
          hostCookies.remove(hostCookies.keys.first);
        }
      }
      hostCookies[name] = stored;
    }
  }

  /// Removes all cookies stored for this extension.
  void clear() {
    _cookiesByHost.clear();
  }
}

/// Executes outbound HTTP requests with strict `allowedHosts` validation,
/// DNS-pinned public egress, manual redirect re-validation, cross-origin
/// header stripping, optional Japanese proxy routing with DNS checks on both
/// proxy hops and targets, and streaming byte caps.
final class OutboundHttpExecutor {
  OutboundHttpExecutor({
    this.jpProxyUri,
    this.maxRedirects = defaultMaxRedirects,
    this.timeout = defaultTimeout,
    http.Client? directClient,
    http.Client? proxyClient,
    DnsLookup? dnsLookup,
    SocketConnector? socketConnector,
    SecretRedactor? redactor,
  }) : _ownsDirectClient = directClient == null,
       _ownsProxyClient = proxyClient == null,
       _dnsLookup = dnsLookup ?? InternetAddress.lookup,
       _directClient =
           directClient ??
           PublicHttpClient(
             maxRedirects: 0,
             timeout: timeout,
             maxResponseBytes: defaultDirectClientCeilingBytes,
             dnsLookup: dnsLookup,
             socketConnector: socketConnector,
           ),
       _proxyClient =
           proxyClient ??
           _buildProxyClient(
             jpProxyUri,
             timeout,
             dnsLookup ?? InternetAddress.lookup,
             socketConnector,
           ) {
    if (maxRedirects < 0) {
      throw ArgumentError.value(maxRedirects, 'maxRedirects', 'Must be >= 0.');
    }
    if (jpProxyUri != null) {
      redactor?.registerUrl(jpProxyUri.toString());
    }
  }

  static const int defaultMaxRedirects = 5;
  static const Duration defaultTimeout = Duration(seconds: 30);
  static const int defaultDirectClientCeilingBytes = 512 * 1024 * 1024;

  final Uri? jpProxyUri;
  final int maxRedirects;
  final Duration timeout;

  final bool _ownsDirectClient;
  final bool _ownsProxyClient;
  final http.Client _directClient;
  final http.Client? _proxyClient;
  final DnsLookup _dnsLookup;
  bool _closed = false;

  static http.Client? _buildProxyClient(
    Uri? proxyUri,
    Duration timeout,
    DnsLookup dnsLookup,
    SocketConnector? socketConnector,
  ) {
    if (proxyUri == null) {
      return null;
    }
    return _ConfiguredProxyHttpClient(
      proxyUri: proxyUri,
      timeout: timeout,
      dnsLookup: dnsLookup,
      socketConnector: socketConnector,
    );
  }

  /// Executes an outbound request under [allowedHosts] and [jpProxyPolicy],
  /// buffering the response body up to [maxBytes].
  Future<OutboundHttpResult> execute({
    required String url,
    String method = 'GET',
    Map<String, String> headers = const <String, String>{},
    Uint8List? bodyBytes,
    required List<String> allowedHosts,
    required JpProxyPolicy jpProxyPolicy,
    required int maxBytes,
    ExtensionCookieJar? cookieJar,
    bool followRedirects = true,
  }) async {
    final deadline = DateTime.now().add(timeout);
    final finalHop = await _openFinalHop(
      url: url,
      method: method,
      headers: headers,
      bodyBytes: bodyBytes,
      allowedHosts: allowedHosts,
      jpProxyPolicy: jpProxyPolicy,
      maxBytes: maxBytes,
      deadline: deadline,
      cookieJar: cookieJar,
      followRedirects: followRedirects,
    );
    final body = await readBoundedResponseBytes(
      finalHop.hop.stream,
      maxBytes: maxBytes,
      deadline: deadline,
      timeoutMessage: 'Outbound response timed out.',
    );
    return OutboundHttpResult(
      statusCode: finalHop.hop.statusCode,
      finalUrl: finalHop.finalUrl,
      headers: finalHop.hop.headers,
      bodyBytes: body,
    );
  }

  /// Executes an outbound request under [allowedHosts] and [jpProxyPolicy],
  /// returning a lazy bounded response stream instead of buffering the full
  /// body in memory.
  Future<OutboundHttpStreamResult> executeStream({
    required String url,
    String method = 'GET',
    Map<String, String> headers = const <String, String>{},
    Uint8List? bodyBytes,
    required List<String> allowedHosts,
    required JpProxyPolicy jpProxyPolicy,
    required int maxBytes,
    ExtensionCookieJar? cookieJar,
    bool followRedirects = true,
  }) async {
    final deadline = DateTime.now().add(timeout);
    final finalHop = await _openFinalHop(
      url: url,
      method: method,
      headers: headers,
      bodyBytes: bodyBytes,
      allowedHosts: allowedHosts,
      jpProxyPolicy: jpProxyPolicy,
      maxBytes: maxBytes,
      deadline: deadline,
      cookieJar: cookieJar,
      followRedirects: followRedirects,
    );
    return OutboundHttpStreamResult(
      statusCode: finalHop.hop.statusCode,
      finalUrl: finalHop.finalUrl,
      headers: finalHop.hop.headers,
      contentLength: finalHop.hop.contentLength,
      bodyStream: _wrapBoundedStream(
        finalHop.hop.stream,
        maxBytes: maxBytes,
        deadline: deadline,
      ),
    );
  }

  Future<({_OpenedHop hop, String finalUrl})> _openFinalHop({
    required String url,
    required String method,
    required Map<String, String> headers,
    required Uint8List? bodyBytes,
    required List<String> allowedHosts,
    required JpProxyPolicy jpProxyPolicy,
    required int maxBytes,
    required DateTime deadline,
    required ExtensionCookieJar? cookieJar,
    required bool followRedirects,
  }) async {
    if (_closed) {
      throw StateError('OutboundHttpExecutor has already been closed.');
    }
    if (maxBytes <= 0) {
      throw const ValidationError('maxBytes must be positive.');
    }

    final normalizedHosts = normalizeAllowedHosts(allowedHosts);
    var currentUri = validateAllowedPublicHttpUrl(
      url,
      allowedHosts: normalizedHosts,
    );
    var currentMethod = method.trim().toUpperCase();
    if (currentMethod.isEmpty ||
        containsControlCharacters(currentMethod) ||
        !_httpMethodPattern.hasMatch(currentMethod)) {
      throw ValidationError('Invalid HTTP method: "$method".');
    }
    var currentBody = bodyBytes;
    final currentHeaders = _copyAllowedRequestHeaders(headers);

    var redirectCount = 0;
    var crossedOrigin = false;

    while (true) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        throw const UpstreamError('Outbound request timed out.');
      }

      final requestHeaders = Map<String, String>.from(currentHeaders);
      if (!crossedOrigin &&
          cookieJar != null &&
          !_hasHeader(requestHeaders, 'cookie')) {
        final storedCookies = cookieJar.headerForHost(
          currentUri.host,
          isHttps: currentUri.scheme.toLowerCase() == 'https',
        );
        if (storedCookies != null && storedCookies.isNotEmpty) {
          requestHeaders['cookie'] = storedCookies;
        }
      }

      final hop = await _openHopWithPolicy(
        uri: currentUri,
        method: currentMethod,
        headers: requestHeaders,
        bodyBytes: currentBody,
        jpProxyPolicy: jpProxyPolicy,
        maxBytes: maxBytes,
        deadline: deadline,
      );

      if (cookieJar != null && hop.setCookieHeaders.isNotEmpty) {
        cookieJar.recordSetCookies(currentUri.host, hop.setCookieHeaders);
      }

      final location = hop.headers['location'];
      if (followRedirects &&
          isHttpRedirectStatus(hop.statusCode) &&
          location != null &&
          location.isNotEmpty) {
        await discardResponseStream(hop.stream);
        redirectCount += 1;
        if (redirectCount > maxRedirects) {
          throw const UpstreamError('Too many redirects.');
        }
        final redirect = resolveHttpRedirect(
          statusCode: hop.statusCode,
          currentUri: currentUri,
          location: location,
          currentMethod: currentMethod,
          headers: currentHeaders,
          validateTarget: (resolvedUrl) => validateAllowedPublicHttpUrl(
            resolvedUrl,
            allowedHosts: normalizedHosts,
          ),
        );
        if (redirect.crossedOrigin) {
          crossedOrigin = true;
        }
        currentUri = redirect.nextUri;
        currentMethod = redirect.nextMethod;
        if (redirect.stripBody) {
          currentBody = null;
        }
        continue;
      }

      return (hop: hop, finalUrl: currentUri.toString());
    }
  }

  Future<_OpenedHop> _openHopWithPolicy({
    required Uri uri,
    required String method,
    required Map<String, String> headers,
    required Uint8List? bodyBytes,
    required JpProxyPolicy jpProxyPolicy,
    required int maxBytes,
    required DateTime deadline,
  }) async {
    Duration remainingBudget() {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        throw const UpstreamError('Outbound request timed out.');
      }
      return remaining;
    }

    switch (jpProxyPolicy) {
      case JpProxyPolicy.never:
        return _openSingleHop(
          client: _directClient,
          uri: uri,
          method: method,
          headers: headers,
          bodyBytes: bodyBytes,
          maxBytes: maxBytes,
          deadline: deadline,
        );
      case JpProxyPolicy.always:
        final proxyClient = _proxyClient;
        if (proxyClient == null) {
          throw const ServiceUnavailableError(
            'JP proxy routing is required by policy "always", but JP_PROXY_URL is not configured.',
          );
        }
        await _assertPublicProxyHops(uri, remainingBudget);
        return _openSingleHop(
          client: proxyClient,
          uri: uri,
          method: method,
          headers: headers,
          bodyBytes: bodyBytes,
          maxBytes: maxBytes,
          deadline: deadline,
        );
      case JpProxyPolicy.fallback403451:
        final directHop = await _openSingleHop(
          client: _directClient,
          uri: uri,
          method: method,
          headers: headers,
          bodyBytes: bodyBytes,
          maxBytes: maxBytes,
          deadline: deadline,
        );
        if ((directHop.statusCode == HttpStatus.forbidden ||
                directHop.statusCode ==
                    HttpStatus.unavailableForLegalReasons) &&
            _proxyClient != null) {
          await discardResponseStream(directHop.stream);
          await _assertPublicProxyHops(uri, remainingBudget);
          return _openSingleHop(
            client: _proxyClient,
            uri: uri,
            method: method,
            headers: headers,
            bodyBytes: bodyBytes,
            maxBytes: maxBytes,
            deadline: deadline,
          );
        }
        return directHop;
    }
  }

  Future<void> _assertPublicProxyHops(
    Uri targetUri,
    Duration Function() remainingBudget,
  ) async {
    final proxyUri = jpProxyUri;
    if (proxyUri != null) {
      await assertPublicHostResolution(
        proxyUri.host,
        dnsLookup: _dnsLookup,
        timeout: remainingBudget(),
        label: 'JP_PROXY_URL host',
      );
    }
    await assertPublicHostResolution(
      targetUri.host,
      dnsLookup: _dnsLookup,
      timeout: remainingBudget(),
      label: 'Outbound target host',
    );
  }

  Future<_OpenedHop> _openSingleHop({
    required http.Client client,
    required Uri uri,
    required String method,
    required Map<String, String> headers,
    required Uint8List? bodyBytes,
    required int maxBytes,
    required DateTime deadline,
  }) async {
    final sendRemaining = deadline.difference(DateTime.now());
    if (sendRemaining <= Duration.zero) {
      throw const UpstreamError('Outbound request timed out.');
    }
    final request = http.Request(method, uri)..followRedirects = false;
    request.headers.addAll(headers);
    if (bodyBytes != null && bodyBytes.isNotEmpty) {
      request.bodyBytes = bodyBytes;
    }

    final http.StreamedResponse response;
    final sendFuture = client.send(request);
    try {
      response = await sendFuture.timeout(sendRemaining);
    } on TimeoutException {
      unawaited(
        sendFuture.then(
          (lateResponse) => discardResponseStream(lateResponse.stream),
          onError: (Object _) {},
        ),
      );
      throw const UpstreamError('Outbound request timed out.');
    } on SocketException catch (error) {
      throw UpstreamError('Outbound connection failed: ${error.message}');
    } on HttpException catch (error) {
      throw UpstreamError('Outbound HTTP error: ${error.message}');
    }

    final declaredLength = response.contentLength;
    if (declaredLength != null && declaredLength > maxBytes) {
      await discardResponseStream(response.stream);
      throw UpstreamError(
        'Response exceeded maximum allowed size of $maxBytes bytes.',
        code: 'response_size_exceeded',
      );
    }

    final normalizedHeaders = <String, String>{};
    for (final entry in response.headers.entries) {
      normalizedHeaders[entry.key.toLowerCase()] = entry.value;
    }

    final setCookieValues = _extractSetCookieHeaders(response);
    return _OpenedHop(
      statusCode: response.statusCode,
      headers: normalizedHeaders,
      setCookieHeaders: setCookieValues,
      contentLength: declaredLength,
      stream: response.stream,
    );
  }

  static Stream<List<int>> _wrapBoundedStream(
    Stream<List<int>> source, {
    required int maxBytes,
    required DateTime deadline,
  }) async* {
    var totalBytes = 0;
    final iterator = StreamIterator<List<int>>(source);
    try {
      while (true) {
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) {
          throw const UpstreamError('Outbound response timed out.');
        }
        final bool hasNext;
        try {
          hasNext = await iterator.moveNext().timeout(remaining);
        } on TimeoutException {
          throw const UpstreamError('Outbound response timed out.');
        }
        if (!hasNext) {
          break;
        }
        if (DateTime.now().isAfter(deadline)) {
          throw const UpstreamError('Outbound response timed out.');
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

  static const Set<String> _managedRequestHeaders = <String>{
    'host',
    'content-length',
    'transfer-encoding',
    'connection',
  };

  Map<String, String> _copyAllowedRequestHeaders(Map<String, String> headers) {
    final sanitized = sanitizeHttpHeaders(headers);
    final result = <String, String>{};
    for (final entry in sanitized.entries) {
      if (_managedRequestHeaders.contains(entry.key.toLowerCase())) {
        continue;
      }
      result[entry.key] = entry.value;
    }
    return result;
  }

  bool _hasHeader(Map<String, String> headers, String targetLowerName) {
    for (final key in headers.keys) {
      if (key.toLowerCase() == targetLowerName) {
        return true;
      }
    }
    return false;
  }

  List<String> _extractSetCookieHeaders(http.StreamedResponse response) {
    if (response is MultiHeaderStreamedResponse) {
      return response.rawHeaders['set-cookie'] ?? const <String>[];
    }
    final splitValues = response.headersSplitValues['set-cookie'];
    if (splitValues != null && splitValues.isNotEmpty) {
      return splitValues;
    }
    final raw = response.headers['set-cookie'];
    if (raw == null || raw.isEmpty) {
      return const <String>[];
    }
    return <String>[raw];
  }

  /// Releases owned HTTP clients. Idempotent.
  void close() {
    if (_closed) {
      return;
    }
    _closed = true;
    if (_ownsDirectClient) {
      _directClient.close();
    }
    if (_ownsProxyClient) {
      _proxyClient?.close();
    }
  }
}

final class _OpenedHop {
  const _OpenedHop({
    required this.statusCode,
    required this.headers,
    required this.setCookieHeaders,
    required this.contentLength,
    required this.stream,
  });

  final int statusCode;
  final Map<String, String> headers;
  final List<String> setCookieHeaders;
  final int? contentLength;
  final Stream<List<int>> stream;
}

/// Non-redirecting HTTP client routing traffic through an operator-configured
/// HTTP(S) proxy with DNS pinning on the proxy hop itself.
final class _ConfiguredProxyHttpClient extends http.BaseClient {
  _ConfiguredProxyHttpClient({
    required Uri proxyUri,
    required this.timeout,
    required this._dnsLookup,
    this._socketConnector,
  }) : _proxyUri = proxyUri,
       _httpClient = HttpClient() {
    final authority = formatProxyAuthority(proxyUri);
    _httpClient
      ..autoUncompress = true
      ..connectionTimeout = timeout
      ..idleTimeout = Duration.zero
      ..userAgent = null;
    _httpClient.findProxy = (_) => 'PROXY $authority';
    _httpClient.connectionFactory = _createPinnedProxyConnection;

    if (proxyUri.userInfo.isNotEmpty) {
      final separatorIndex = proxyUri.userInfo.indexOf(':');
      final username = separatorIndex >= 0
          ? Uri.decodeComponent(proxyUri.userInfo.substring(0, separatorIndex))
          : Uri.decodeComponent(proxyUri.userInfo);
      final password = separatorIndex >= 0
          ? Uri.decodeComponent(proxyUri.userInfo.substring(separatorIndex + 1))
          : '';
      final port = proxyUri.hasPort
          ? proxyUri.port
          : (proxyUri.scheme.toLowerCase() == 'https' ? 443 : 80);
      _httpClient.addProxyCredentials(
        proxyUri.host,
        port,
        '',
        HttpClientBasicCredentials(username, password),
      );
    }
  }

  final Uri _proxyUri;
  final Duration timeout;
  final DnsLookup _dnsLookup;
  final SocketConnector? _socketConnector;
  final HttpClient _httpClient;
  bool _closed = false;

  Future<ConnectionTask<Socket>> _createPinnedProxyConnection(
    Uri url,
    String? proxyHost,
    int? proxyPort,
  ) async {
    final targetHost = (proxyHost != null && proxyHost.isNotEmpty)
        ? proxyHost
        : _proxyUri.host;
    final defaultProxyPort = _proxyUri.hasPort
        ? _proxyUri.port
        : (_proxyUri.scheme.toLowerCase() == 'https' ? 443 : 80);
    final targetPort = proxyPort ?? defaultProxyPort;
    final deadline = DateTime.now().add(timeout);

    Duration remainingTimeout() {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        throw const UpstreamError('Outbound proxy request timed out.');
      }
      return remaining;
    }

    final resolved = await assertPublicHostResolution(
      targetHost,
      dnsLookup: _dnsLookup,
      timeout: remainingTimeout(),
      label: 'JP_PROXY_URL host',
    );

    return createPinnedSocketConnection(
      candidates: resolved,
      port: targetPort,
      useTls: _proxyUri.scheme.toLowerCase() == 'https',
      tlsHost: targetHost,
      remainingTimeout: remainingTimeout,
      socketConnector: _socketConnector,
      cancelMessage: 'Proxy connection cancelled.',
      exhaustedMessage: 'Unable to connect to any resolved proxy address.',
    );
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (_closed) {
      throw StateError('Proxy HTTP client has already been closed.');
    }

    final deadline = DateTime.now().add(timeout);
    final openRemaining = deadline.difference(DateTime.now());
    if (openRemaining <= Duration.zero) {
      throw const UpstreamError('Outbound proxy request timed out.');
    }

    final HttpClientRequest ioRequest;
    final openFuture = _httpClient.openUrl(request.method, request.url);
    try {
      ioRequest = await openFuture.timeout(openRemaining);
    } on TimeoutException {
      unawaited(
        openFuture.then(abortHttpClientRequest, onError: (Object _) {}),
      );
      throw const UpstreamError('Outbound proxy request timed out.');
    }

    try {
      ioRequest.followRedirects = false;
      applyManagedRequestHeaders(
        ioRequest,
        request.url,
        request.headers,
        persistentConnection: false,
      );
      final bodyBytes = await readBoundedRequestBody(
        request,
        deadline: deadline,
        maxBytes: PublicHttpClient.maxBufferedRequestBodyBytes,
        timeoutMessage: 'Outbound proxy request timed out.',
      );
      if (bodyBytes.isNotEmpty) {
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
      throw const UpstreamError('Outbound proxy request timed out.');
    }

    final HttpClientResponse ioResponse;
    try {
      ioResponse = await ioRequest.close().timeout(closeRemaining);
    } on TimeoutException {
      abortHttpClientRequest(ioRequest);
      throw const UpstreamError('Outbound proxy request timed out.');
    }

    final extracted = extractHttpHeaders(ioResponse.headers);
    final declaredLength = ioResponse.contentLength >= 0
        ? ioResponse.contentLength
        : null;
    return MultiHeaderStreamedResponse(
      ioResponse,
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

  @override
  void close() {
    if (_closed) {
      return;
    }
    _closed = true;
    _httpClient.close(force: true);
  }
}
