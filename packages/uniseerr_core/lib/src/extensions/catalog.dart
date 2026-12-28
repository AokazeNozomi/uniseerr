import 'dart:convert';

import 'package:http/http.dart' as http;

import '../errors/domain_errors.dart';
import '../security/host_pacer.dart';
import '../security/public_http_client.dart';
import '../security/secret_redactor.dart';
import '../security/url_policy.dart';
import 'provider.dart';

/// Bind credentials to a host chosen by the application, outside JavaScript.
final class CatalogExtension {
  CatalogExtension(
    this.id,
    this.host, {
    http.Client? client,
    this.querySecret,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 20),
  }) : _client =
           client ??
           PublicHttpClient(
             httpsOnly: true,
             allowedHosts: {host},
             exactHostOnly: true,
             maxRedirects: 0,
             timeout: timeout,
           ),
       _owns = client == null {
    if (querySecret != null && querySecret!.isNotEmpty) {
      redactor?.register(querySecret);
    }
  }
  final String id;
  final String host;
  final String? querySecret;
  final http.Client _client;
  final bool _owns;
  void close() {
    if (_owns) _client.close();
  }

  Future<List<Map<String, Object?>>> items(
    String operation,
    Map<String, Object?> input,
  ) async {
    final extension = await ProviderExtension.load(id);
    final result = await extension.invoke(
      operation,
      input,
      request: (plan) async {
        final query = Map<String, String>.from(plan['query'] as Map? ?? {});
        if (querySecret != null && querySecret!.isNotEmpty) {
          query[plan['credential']! as String] = querySecret!;
        }
        final path = plan['path']! as String;
        if (!path.startsWith('/') ||
            path.startsWith('//') ||
            path.contains(r'\') ||
            containsControlCharacters(path) ||
            path
                .split('/')
                .any((segment) => segment == '..' || segment == '.')) {
          throw const ForbiddenError('Invalid provider path.');
        }
        final url = Uri.https(host, path, query.isEmpty ? null : query);
        final body = plan['body'];
        final request = http.Request(body == null ? 'GET' : 'POST', url)
          ..followRedirects = false
          ..headers['accept'] = 'application/json';
        if (body != null) {
          request.headers['content-type'] = 'application/json';
          request.body = jsonEncode(body);
        }
        final http.Response response;
        try {
          await HostPacer.shared.wait(request.url);
          response = await http.Response.fromStream(
            await _client.send(request),
          );
        } on DomainError {
          rethrow;
        } catch (_) {
          throw UpstreamError('$id request failed.');
        }
        if (response.statusCode == 404) {
          throw NotFoundError('$id item not found.');
        }
        if (response.statusCode == 429) {
          throw RateLimitError('$id rate limit exceeded.');
        }
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw UpstreamError(
            '$id request failed (HTTP ${response.statusCode}).',
          );
        }
        final String raw;
        try {
          raw = utf8.decode(response.bodyBytes);
        } on FormatException {
          throw UpstreamError('$id returned invalid UTF-8 response.');
        }
        if (querySecret != null &&
            querySecret!.isNotEmpty &&
            raw.contains(querySecret!)) {
          throw const UpstreamError('Unexpected credential in response.');
        }
        return {'body': raw};
      },
    );
    return (result['items']! as List<Object?>).cast<Map<String, Object?>>();
  }
}
