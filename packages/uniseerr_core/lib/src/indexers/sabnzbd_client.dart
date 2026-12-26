import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import '../errors/domain_errors.dart';
import '../extensions/provider.dart';
import '../security/secret_redactor.dart';
import '../security/service_http_client.dart';

/// Queue or history entry returned by SABnzbd.
@immutable
final class SabnzbdItem {
  const SabnzbdItem({
    required this.nzoId,
    required this.name,
    required this.status,
    required this.category,
    required this.progressPercent,
    this.storagePath,
    this.failMessage,
  });

  final String nzoId;
  final String name;
  final String status;
  final String category;
  final double progressPercent;
  final String? storagePath;
  final String? failMessage;
}

/// Client for SABnzbd's JSON HTTP API.
class SabnzbdClient {
  SabnzbdClient({
    required String baseUrl,
    required this._apiKey,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 30),
  }) : _serviceClient = ServiceHttpClient(
         baseUrl: baseUrl,
         serviceName: 'SABnzbd',
         httpClient: httpClient,
         redactor: redactor,
         timeout: timeout,
       ) {
    _serviceClient.redactor.register(_apiKey);
  }

  final String _apiKey;
  final ServiceHttpClient _serviceClient;

  Future<Map<String, Object?>> _invoke(
    String op,
    Map<String, Object?> input,
  ) async {
    final extension = await ProviderExtension.load('sabnzbd');
    return extension.invoke(
      op,
      input,
      request: (plan) async {
        final query = (plan['query']! as Map<String, Object?>)
            .cast<String, String>();
        final uri = _serviceClient.buildUri(
          plan['path']! as String,
          queryParameters: {...query, 'apikey': _apiKey},
        );
        final response = await _serviceClient.send(
          http.Request('GET', uri)..headers['accept'] = 'application/json',
        );
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw UpstreamError(
            _serviceClient.formatHttpErrorMessage(
              response.statusCode,
              response.body,
            ),
          );
        }
        return {'body': response.body};
      },
    );
  }

  Future<bool> testConnection() async =>
      (await _invoke('version', {}))['ok'] == true;
  Future<String> addUrl({
    required String nzbUrl,
    required String category,
    String? nzbName,
  }) async =>
      (await _invoke('addurl', {
            'url': nzbUrl,
            'name': nzbName,
            'category': category,
          }))['id']!
          as String;
  Future<List<SabnzbdItem>> getQueue({String? category}) =>
      _list('queue', category);
  Future<List<SabnzbdItem>> getHistory({String? category, int limit = 30}) =>
      _list('history', category, limit);
  Future<List<SabnzbdItem>> _list(
    String op,
    String? category, [
    int? limit,
  ]) async {
    final data = await _invoke(op, {'category': category, 'limit': limit});
    return [
      for (final item
          in (data['items']! as List<Object?>).cast<Map<String, Object?>>())
        SabnzbdItem(
          nzoId: item['id']! as String,
          name: item['name']! as String,
          category: item['category']! as String,
          status: item['status']! as String,
          progressPercent: (item['progress']! as num).toDouble(),
          storagePath: item['path'] as String?,
          failMessage: item['error'] as String?,
        ),
    ];
  }

  void close() => _serviceClient.close();
}
