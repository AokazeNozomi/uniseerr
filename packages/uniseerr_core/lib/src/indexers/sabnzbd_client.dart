import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import '../errors/domain_errors.dart';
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

  Future<Map<String, Object?>> _requestApi(
    String mode, {
    String? category,
    int? limit,
    String? nzbUrl,
    String? nzbName,
  }) async {
    final uri = _serviceClient.buildUri(
      '/api',
      queryParameters: <String, Object?>{
        'mode': mode,
        'output': 'json',
        'apikey': _apiKey,
        if (category != null && category.isNotEmpty) 'cat': category,
        'limit': ?limit?.toString(),
        'name': ?nzbUrl,
        if (nzbName != null && nzbName.isNotEmpty) 'nzbname': nzbName,
      },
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
    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      throw const UpstreamError('SABnzbd returned invalid JSON.');
    }
    if (decoded is! Map) {
      throw const UpstreamError('Expected JSON object from SABnzbd.');
    }
    return Map<String, Object?>.from(decoded);
  }

  Future<bool> testConnection() async {
    final data = await _requestApi('version');
    final version = data['version'];
    return version != null && version != false && '$version'.isNotEmpty;
  }

  Future<String> addUrl({
    required String nzbUrl,
    required String category,
    String? nzbName,
  }) async {
    final data = await _requestApi(
      'addurl',
      category: category,
      nzbUrl: nzbUrl,
      nzbName: nzbName,
    );
    final nzoIds = data['nzo_ids'];
    if (data['status'] == false ||
        nzoIds is! List ||
        nzoIds.isEmpty ||
        nzoIds.first is! String) {
      throw const UpstreamError('SABnzbd failed to queue NZB.');
    }
    return nzoIds.first as String;
  }

  Future<List<SabnzbdItem>> getQueue({String? category}) =>
      _list('queue', category);

  Future<List<SabnzbdItem>> getHistory({String? category, int limit = 30}) =>
      _list('history', category, limit);

  Future<List<SabnzbdItem>> _list(
    String mode,
    String? categoryFilter, [
    int? limit,
  ]) async {
    final data = await _requestApi(
      mode,
      category: categoryFilter,
      limit: limit,
    );
    final section = data[mode];
    if (section is! Map) {
      throw const UpstreamError('SABnzbd returned an invalid listing.');
    }
    final rawSlots = section['slots'];
    final slots = rawSlots is List ? rawSlots : const <Object?>[];
    final isHistory = mode == 'history';
    final items = <SabnzbdItem>[];
    for (final slot in slots) {
      if (slot is! Map) {
        continue;
      }
      final nzoId = slot['nzo_id'];
      if (nzoId is! String) {
        continue;
      }
      final category =
          ((isHistory ? slot['category'] : slot['cat']) as String?) ?? '';
      if (categoryFilter != null &&
          categoryFilter.isNotEmpty &&
          categoryFilter.toLowerCase() != category.toLowerCase()) {
        continue;
      }
      final status = (slot['status'] as String?) ?? 'unknown';
      final progress = isHistory
          ? (status.toLowerCase() == 'completed' ? 100.0 : 0.0)
          : (double.tryParse('${slot['percentage'] ?? 0}') ?? 0.0);
      items.add(
        SabnzbdItem(
          nzoId: nzoId,
          name:
              ((isHistory ? slot['name'] : slot['filename']) as String?) ?? '',
          status: status,
          category: category,
          progressPercent: progress,
          storagePath: slot['storage'] as String?,
          failMessage: slot['fail_message'] as String?,
        ),
      );
    }
    return items;
  }

  void close() => _serviceClient.close();
}
