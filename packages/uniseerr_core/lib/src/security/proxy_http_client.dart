import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../errors/domain_errors.dart';
import 'http_io_helpers.dart';
import 'public_http_client.dart';
import 'url_policy.dart';

final RegExp _whitespacePattern = RegExp(r'\s');

/// Resolves [host] via DNS (or parses an IP literal) and fails closed if any
/// resulting address is non-public or if [host] is single-label or reserved.
///
/// Returns the verified list of resolved [InternetAddress] instances.
Future<List<InternetAddress>> assertPublicHostResolution(
  String host, {
  DnsLookup? dnsLookup,
  Duration timeout = const Duration(seconds: 10),
  String label = 'Outbound host',
}) async {
  var normalized = host.trim();
  if (normalized.isEmpty ||
      containsControlCharacters(normalized) ||
      _whitespacePattern.hasMatch(normalized)) {
    throw ForbiddenError('$label "$host" is invalid.');
  }
  if (normalized.startsWith('[') && normalized.endsWith(']')) {
    normalized = normalized.substring(1, normalized.length - 1);
  }
  final literalAddress = parseIpAddress(normalized);
  if (literalAddress != null) {
    if (!isPublicIpAddress(literalAddress)) {
      throw ForbiddenError('$label "$host" is blocked: non-public IP address.');
    }
    return <InternetAddress>[unwrapIpv4MappedAddress(literalAddress)];
  }
  if (isReservedOrSingleLabelDomain(normalized)) {
    throw ForbiddenError(
      '$label "$host" is blocked by internal domain policy.',
    );
  }

  final resolver = dnsLookup ?? InternetAddress.lookup;
  final List<InternetAddress> addresses;
  try {
    addresses = await resolver(normalized).timeout(timeout);
  } on TimeoutException {
    throw const UpstreamError('Outbound DNS lookup timed out.');
  } on SocketException catch (error) {
    throw ForbiddenError(
      'DNS resolution failed for "$normalized": ${error.message}',
    );
  }
  if (addresses.isEmpty) {
    throw ForbiddenError('DNS resolution returned no addresses for "$host".');
  }
  final unwrapped = <InternetAddress>[];
  for (final address in addresses) {
    if (!isPublicIpAddress(address)) {
      throw ForbiddenError(
        '$label "$host" resolved to a non-public IP address.',
      );
    }
    unwrapped.add(unwrapIpv4MappedAddress(address));
  }
  return unwrapped;
}

/// Formats a `host:port` authority from a validated proxy [Uri].
String formatProxyAuthority(Uri proxyUri) {
  final port = proxyUri.hasPort
      ? proxyUri.port
      : (proxyUri.scheme.toLowerCase() == 'https' ? 443 : 80);
  final host = proxyUri.host.contains(':')
      ? '[${proxyUri.host}]'
      : proxyUri.host;
  return '$host:$port';
}

/// Non-redirecting HTTP client routing traffic through an operator-configured
/// HTTP(S) proxy with target SSRF enforcement and pinned proxy sockets.
///
/// Every request validates the target URL against [validatePublicHttpUrl] and
/// resolves/validates the target host via [assertPublicHostResolution] before
/// opening a connection to the proxy. When [allowPrivateProxyHost] is `false`
/// (the default), the proxy hop itself must also resolve exclusively to public
/// IP addresses. Set [allowPrivateProxyHost] to `true` only for an
/// operator-configured Docker sidecar proxy (for example
/// `http://gluetun-jp:8888`); target host validation remains strictly
/// fail-closed.
final class ConfiguredProxyHttpClient extends http.BaseClient {
  ConfiguredProxyHttpClient({
    required Uri proxyUri,
    this.httpsOnly = false,
    this.allowedHosts,
    this.exactHostOnly = false,
    this.allowPrivateProxyHost = false,
    this.maxResponseBytes = 10 * 1024 * 1024,
    this.timeout = const Duration(seconds: 30),
    DnsLookup? dnsLookup,
    this._socketConnector,
  }) : _proxyUri = proxyUri,
       _dnsLookup = dnsLookup ?? InternetAddress.lookup,
       _httpClient = HttpClient() {
    final scheme = proxyUri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      throw ArgumentError.value(
        proxyUri,
        'proxyUri',
        'Must use http or https scheme.',
      );
    }
    if (proxyUri.host.isEmpty) {
      throw ArgumentError.value(
        proxyUri,
        'proxyUri',
        'Must include a non-empty host.',
      );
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
          : (scheme == 'https' ? 443 : 80);
      _httpClient.addProxyCredentials(
        proxyUri.host,
        port,
        '',
        HttpClientBasicCredentials(username, password),
      );
    }
  }

  static final Object _requestContextZoneKey = Object();

  final Uri _proxyUri;
  final bool httpsOnly;
  final Set<String>? allowedHosts;
  final bool exactHostOnly;
  final bool allowPrivateProxyHost;
  final int maxResponseBytes;
  final Duration timeout;
  final DnsLookup _dnsLookup;
  final SocketConnector? _socketConnector;
  final HttpClient _httpClient;
  bool _closed = false;

  _ProxyRequestContext? get _currentRequestContext =>
      Zone.current[_requestContextZoneKey] as _ProxyRequestContext?;

  Duration _remainingTimeout() => remainingDeadlineDuration(
    _currentRequestContext?.deadline,
    timeout,
    timeoutMessage: 'Outbound proxy request timed out.',
  );

  Future<List<InternetAddress>> _resolveProxyAddresses(
    String targetHost,
    Duration Function() remainingTimeout,
  ) async {
    final preResolved = _currentRequestContext?.proxyAddresses;
    if (preResolved != null &&
        preResolved.isNotEmpty &&
        targetHost.trim().toLowerCase() == _proxyUri.host.toLowerCase()) {
      return preResolved;
    }
    if (!allowPrivateProxyHost) {
      return assertPublicHostResolution(
        targetHost,
        dnsLookup: _dnsLookup,
        timeout: remainingTimeout(),
        label: 'Outbound proxy host',
      );
    }

    var normalized = targetHost.trim();
    if (normalized.isEmpty ||
        containsControlCharacters(normalized) ||
        _whitespacePattern.hasMatch(normalized)) {
      throw ForbiddenError('Outbound proxy host "$targetHost" is invalid.');
    }
    if (normalized.startsWith('[') && normalized.endsWith(']')) {
      normalized = normalized.substring(1, normalized.length - 1);
    }
    final literalAddress = parseIpAddress(normalized);
    if (literalAddress != null) {
      return <InternetAddress>[unwrapIpv4MappedAddress(literalAddress)];
    }

    final List<InternetAddress> addresses;
    try {
      addresses = await _dnsLookup(normalized).timeout(remainingTimeout());
    } on TimeoutException {
      throw const UpstreamError('Outbound proxy DNS lookup timed out.');
    } on SocketException catch (error) {
      throw ForbiddenError(
        'DNS resolution failed for proxy host "$normalized": ${error.message}',
      );
    }
    if (addresses.isEmpty) {
      throw ForbiddenError(
        'DNS resolution returned no addresses for proxy host "$targetHost".',
      );
    }
    return addresses.map(unwrapIpv4MappedAddress).toList(growable: false);
  }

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

    final resolved = await _resolveProxyAddresses(
      targetHost,
      _remainingTimeout,
    );

    return createPinnedSocketConnection(
      candidates: resolved,
      port: targetPort,
      useTls: _proxyUri.scheme.toLowerCase() == 'https',
      tlsHost: targetHost,
      remainingTimeout: _remainingTimeout,
      socketConnector: _socketConnector,
      cancelMessage: 'Proxy connection cancelled.',
      exhaustedMessage: 'Unable to connect to any resolved proxy address.',
    );
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    return _sendInternal(request);
  }

  /// Sends [request] reusing already-validated [targetAddresses] and optional
  /// [proxyAddresses] so callers like `OutboundHttpExecutor` avoid redundant
  /// DNS lookups on the same hop.
  Future<http.StreamedResponse> sendWithResolvedHosts(
    http.BaseRequest request, {
    required List<InternetAddress> targetAddresses,
    List<InternetAddress>? proxyAddresses,
    DateTime? deadline,
  }) async {
    for (final address in targetAddresses) {
      if (!isPublicIpAddress(address)) {
        throw const ForbiddenError(
          'Outbound connection to non-public target address is blocked.',
        );
      }
    }
    if (!allowPrivateProxyHost && proxyAddresses != null) {
      for (final address in proxyAddresses) {
        if (!isPublicIpAddress(address)) {
          throw const ForbiddenError(
            'Outbound connection to non-public proxy address is blocked.',
          );
        }
      }
    }
    return _sendInternal(
      request,
      targetAlreadyValidated: targetAddresses.isNotEmpty,
      preResolvedProxyAddresses: proxyAddresses,
      deadlineOverride: deadline,
    );
  }

  Future<http.StreamedResponse> _sendInternal(
    http.BaseRequest request, {
    bool targetAlreadyValidated = false,
    List<InternetAddress>? preResolvedProxyAddresses,
    DateTime? deadlineOverride,
  }) async {
    if (_closed) {
      throw StateError('Proxy HTTP client has already been closed.');
    }

    final validatedUri = validatePublicHttpUrl(
      request.url.toString(),
      httpsOnly: httpsOnly,
      allowedHosts: allowedHosts,
      exactHostOnly: exactHostOnly,
    );
    if (validatedUri == null) {
      throw const ForbiddenError(
        'Request URL is blocked by outbound proxy HTTP policy.',
      );
    }

    final deadline = deadlineOverride ?? DateTime.now().add(timeout);
    final context = _ProxyRequestContext(
      deadline: deadline,
      proxyAddresses: preResolvedProxyAddresses,
    );
    return runZoned(
      () => _sendWithDeadline(
        request,
        validatedUri,
        deadline,
        targetAlreadyValidated: targetAlreadyValidated,
      ),
      zoneValues: <Object, Object>{_requestContextZoneKey: context},
    );
  }

  Future<http.StreamedResponse> _sendWithDeadline(
    http.BaseRequest request,
    Uri validatedUri,
    DateTime deadline, {
    required bool targetAlreadyValidated,
  }) async {
    if (!targetAlreadyValidated) {
      await assertPublicHostResolution(
        validatedUri.host,
        dnsLookup: _dnsLookup,
        timeout: _remainingTimeout(),
        label: 'Outbound target host',
      );
    }

    final ioRequest = await openBoundedHttpRequest(
      _httpClient,
      request.method,
      validatedUri,
      deadline: deadline,
      timeoutMessage: 'Outbound proxy request timed out.',
    );

    try {
      ioRequest.followRedirects = false;
      applyManagedRequestHeaders(
        ioRequest,
        validatedUri,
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

    final ioResponse = await closeBoundedHttpRequest(
      ioRequest,
      deadline: deadline,
      timeoutMessage: 'Outbound proxy request timed out.',
    );
    return buildCappedStreamedResponse(
      ioResponse,
      request: request,
      maxResponseBytes: maxResponseBytes,
      deadline: deadline,
      persistentConnection: false,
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

final class _ProxyRequestContext {
  const _ProxyRequestContext({required this.deadline, this.proxyAddresses});

  final DateTime deadline;
  final List<InternetAddress>? proxyAddresses;
}
