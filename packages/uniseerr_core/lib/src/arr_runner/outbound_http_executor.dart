import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import '../errors/domain_errors.dart';
import '../fulfillment/runner_rpc_models.dart';
import '../security/extension_cookie_jar.dart';
import '../security/proxy_http_client.dart';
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

/// Executes outbound HTTP requests with strict `allowedHosts` validation,
/// DNS-pinned public egress, manual redirect re-validation, cross-origin
/// header stripping, optional Japanese proxy routing with DNS checks on both
/// proxy hops and targets, and streaming byte caps.
final class OutboundHttpExecutor {
  OutboundHttpExecutor({
    this.jpProxyUri,
    this.allowPrivateProxyHost = false,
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
             allowPrivateProxyHost,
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
  final bool allowPrivateProxyHost;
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
    bool allowPrivateProxyHost,
    Duration timeout,
    DnsLookup dnsLookup,
    SocketConnector? socketConnector,
  ) {
    if (proxyUri == null) {
      return null;
    }
    return ConfiguredProxyHttpClient(
      proxyUri: proxyUri,
      allowPrivateProxyHost: allowPrivateProxyHost,
      maxResponseBytes: defaultDirectClientCeilingBytes,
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
    if (proxyUri != null && !allowPrivateProxyHost) {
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
