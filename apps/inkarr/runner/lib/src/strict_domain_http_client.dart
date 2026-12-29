import 'package:http/http.dart' as http;
import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Wraps a [PublicHttpClient] so single-label and reserved internal hostnames
/// (`localhost`, `.local`, `.internal`, `.home.arpa`) are rejected before any
/// DNS lookup is issued, optionally delegating `403`/`451` fallback through an
/// [OutboundHttpExecutor] when `JP_PROXY_URL` is configured.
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
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final validatedUri = validatePublicHttpUrlWithDomainPolicy(
      request.url.toString(),
    );
    final executor = _fallbackExecutor;
    if (executor == null || executor.jpProxyUri == null) {
      return _inner.send(request);
    }
    return executor.sendWithProxyFallback(
      request,
      validatedUri: validatedUri,
      sendDirect: _inner.send,
      maxBytes: maxResponseBytes,
      timeout: requestTimeout,
    );
  }

  @override
  void close() {
    if (_ownsInner) {
      _inner.close();
    }
  }
}
