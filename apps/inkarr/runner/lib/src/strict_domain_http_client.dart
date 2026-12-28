import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

const Set<String> _strippedFallbackResponseHeaders = <String>{
  'content-encoding',
  'content-length',
  'transfer-encoding',
};

/// Wraps a [PublicHttpClient] so single-label and reserved internal hostnames
/// (`localhost`, `.local`, `.internal`, `.home.arpa`) are rejected before any
/// DNS lookup is issued, optionally falling back through an
/// [OutboundHttpExecutor] on HTTP 403/451 when `JP_PROXY_URL` is configured.
final class StrictDomainPublicHttpClient extends http.BaseClient {
  StrictDomainPublicHttpClient(
    this._inner, {
    required this._ownsInner,
    this._fallbackExecutor,
    this.requestTimeout = const Duration(seconds: 30),
    this.maxResponseBytes = 64 * 1024 * 1024,
  });

  final PublicHttpClient _inner;
  final bool _ownsInner;
  final OutboundHttpExecutor? _fallbackExecutor;
  final Duration requestTimeout;
  final int maxResponseBytes;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final validatedUri = validatePublicHttpUrlWithDomainPolicy(
      request.url.toString(),
    );
    final executor = _fallbackExecutor;
    if (executor == null || executor.jpProxyUri == null) {
      return _inner.send(request);
    }

    final deadline = DateTime.now().add(requestTimeout);
    final bodyBytes = await readBoundedRequestBody(
      request,
      deadline: deadline,
      maxBytes: maxBufferedRequestBodyBytes,
    );
    final directRequest = http.Request(request.method, validatedUri)
      ..followRedirects = request.followRedirects
      ..headers.addAll(request.headers);
    if (bodyBytes.isNotEmpty) {
      directRequest.bodyBytes = bodyBytes;
    }

    final directResponse = await _inner.send(directRequest);
    if (directResponse.statusCode != HttpStatus.forbidden &&
        directResponse.statusCode != HttpStatus.unavailableForLegalReasons) {
      return directResponse;
    }

    try {
      await directResponse.stream
          .listen((_) {}, onError: (Object _) {}, cancelOnError: true)
          .cancel();
    } on Object {
      // Ignore drain errors before falling back through JP proxy.
    }

    final fallbackResult = await executor.execute(
      url: validatedUri.toString(),
      method: request.method,
      headers: request.headers,
      bodyBytes: bodyBytes.isEmpty ? null : bodyBytes,
      allowedHosts: <String>[validatedUri.host],
      jpProxyPolicy: JpProxyPolicy.always,
      maxBytes: maxResponseBytes,
      followRedirects: false,
    );
    if (request.followRedirects &&
        isHttpRedirectStatus(fallbackResult.statusCode)) {
      throw const UpstreamError('Too many redirects.');
    }
    final sanitizedHeaders = <String, String>{
      for (final entry in fallbackResult.headers.entries)
        if (!_strippedFallbackResponseHeaders.contains(entry.key.toLowerCase()))
          entry.key: entry.value,
    };
    return http.StreamedResponse(
      Stream<List<int>>.value(fallbackResult.bodyBytes),
      fallbackResult.statusCode,
      contentLength: fallbackResult.bodyBytes.length,
      headers: sanitizedHeaders,
      request: request,
    );
  }

  @override
  void close() {
    if (_ownsInner) {
      _inner.close();
    }
  }
}
