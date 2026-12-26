import 'dart:convert';

import 'package:http/http.dart' as http;

import '../errors/domain_errors.dart';
import '../extensions/provider.dart';
import '../fulfillment/fulfillment_models.dart';
import '../security/secret_redactor.dart';
import '../security/service_http_client.dart';

/// Client for searching and grabbing releases through Prowlarr's v1 API.
///
/// Always encodes category and indexer filters as repeated query parameters
/// (for example `categories=7030&categories=6000`) as required by Prowlarr.
class ProwlarrClient {
  ProwlarrClient({
    required String baseUrl,
    required this._apiKey,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 30),
  }) : _serviceClient = ServiceHttpClient(
         baseUrl: baseUrl,
         serviceName: 'Prowlarr',
         httpClient: httpClient,
         redactor: redactor,
         timeout: timeout,
       ) {
    _serviceClient.redactor.register(_apiKey);
  }

  final String _apiKey;
  final ServiceHttpClient _serviceClient;

  Future<Map<String, Object?>> _invoke(
    String operation,
    Map<String, Object?> input,
  ) async {
    final extension = await ProviderExtension.load('prowlarr');
    return extension.invoke(
      operation,
      input,
      request: (plan) async {
        final query = <String, Object>{};
        for (final entry
            in (plan['query'] as Map<String, Object?>? ?? {}).entries) {
          final value = entry.value;
          if (value is List) {
            if (value.isNotEmpty) query[entry.key] = value.cast<String>();
          } else if (value is String) {
            query[entry.key] = value;
          }
        }
        final request = http.Request(
          plan['body'] == null ? 'GET' : 'POST',
          _serviceClient.buildUri(
            plan['path']! as String,
            queryParameters: query,
          ),
        )..headers.addAll({'x-api-key': _apiKey, 'accept': 'application/json'});
        if (plan['body'] != null) {
          request.headers['content-type'] = 'application/json; charset=utf-8';
          request.body = jsonEncode(plan['body']);
        }
        final response = await _serviceClient.send(request);
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw _mapError(response.statusCode, response.body);
        }
        return {'status': response.statusCode, 'body': response.body};
      },
    );
  }

  Future<bool> testConnection() async =>
      (await _invoke('test', {}))['ok'] == true;
  Future<List<FulfillmentReleaseCandidate>> search({
    required String query,
    List<int> categories = const [],
    List<int> indexerIds = const [],
    int limit = 100,
    bool preferUsenet = true,
  }) async {
    final result = await _invoke('search', {
      'query': query,
      'categories': categories,
      'indexerIds': indexerIds,
      'limit': limit,
      'preferUsenet': preferUsenet,
    });
    return (result['items']! as List<Object?>)
        .cast<Map<String, Object?>>()
        .map(FulfillmentReleaseCandidate.fromJson)
        .toList();
  }

  Future<void> grabRelease({
    required String guid,
    required int indexerId,
  }) async {
    await _invoke('grab', {'guid': guid, 'indexerId': indexerId});
  }

  void close() => _serviceClient.close();

  DomainError _mapError(int statusCode, String rawBody) {
    final message = _serviceClient.formatHttpErrorMessage(statusCode, rawBody);
    return switch (statusCode) {
      401 => UnauthorizedError(message),
      403 => ForbiddenError(message),
      404 => NotFoundError(message),
      429 => RateLimitError(message),
      _ => UpstreamError(message),
    };
  }
}
