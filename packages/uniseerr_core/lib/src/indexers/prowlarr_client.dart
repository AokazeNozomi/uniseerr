import 'dart:convert';

import 'package:http/http.dart' as http;

import '../errors/domain_errors.dart';
import '../fulfillment/fulfillment_models.dart';
import '../security/secret_redactor.dart';
import '../security/service_http_client.dart';

final RegExp _usenetProtocolPattern = RegExp(
  r'^(?:usenet|nzb)$',
  caseSensitive: false,
);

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

  Map<String, String> get _headers => <String, String>{
    'x-api-key': _apiKey,
    'accept': 'application/json',
  };

  Future<bool> testConnection() async {
    final response = await _serviceClient.send(
      http.Request('GET', _serviceClient.buildUri('/api/v1/system/status'))
        ..headers.addAll(_headers),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _serviceClient.mapHttpError(response.statusCode, response.body);
    }
    return response.statusCode == 200;
  }

  Future<List<FulfillmentReleaseCandidate>> search({
    required String query,
    List<int> categories = const <int>[],
    List<int> indexerIds = const <int>[],
    int limit = 100,
    bool preferUsenet = true,
  }) async {
    final uri = _serviceClient.buildUri(
      '/api/v1/search',
      queryParameters: <String, Object?>{
        'type': 'search',
        'query': query,
        'limit': '$limit',
        if (categories.isNotEmpty)
          'categories': categories.map((id) => '$id').toList(growable: false),
        if (indexerIds.isNotEmpty)
          'indexerIds': indexerIds.map((id) => '$id').toList(growable: false),
      },
    );
    final response = await _serviceClient.send(
      http.Request('GET', uri)..headers.addAll(_headers),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _serviceClient.mapHttpError(response.statusCode, response.body);
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      throw const UpstreamError('Prowlarr returned invalid JSON.');
    }
    if (decoded is! List) {
      throw const UpstreamError('Expected JSON array from Prowlarr.');
    }
    final items = <FulfillmentReleaseCandidate>[];
    for (final row in decoded) {
      if (row is! Map) {
        continue;
      }
      final guid = row['guid'];
      final indexerId = row['indexerId'];
      final title = row['title'];
      if (guid is! String || indexerId is! num || title is! String) {
        continue;
      }
      final rawSize = row['size'];
      final sizeBytes = rawSize is num ? rawSize.truncate() : 0;
      final protocol = row['protocol'] is String
          ? row['protocol'] as String
          : 'unknown';
      items.add(
        FulfillmentReleaseCandidate(
          guid: guid,
          indexerId: indexerId.truncate(),
          indexerName: row['indexer'] as String?,
          title: title,
          sizeBytes: sizeBytes,
          protocol: protocol,
          seeders: (row['seeders'] as num?)?.toInt(),
          ageDays: (row['age'] as num?)?.truncate(),
          downloadUrl: row['downloadUrl'] as String?,
          infoUrl: row['infoUrl'] as String?,
        ),
      );
    }

    int protocolRank(FulfillmentReleaseCandidate candidate) =>
        preferUsenet && _usenetProtocolPattern.hasMatch(candidate.protocol)
        ? 1
        : 0;
    items.sort((left, right) {
      final rankComparison = protocolRank(right).compareTo(protocolRank(left));
      if (rankComparison != 0) {
        return rankComparison;
      }
      final seedersComparison = (right.seeders ?? 0).compareTo(
        left.seeders ?? 0,
      );
      if (seedersComparison != 0) {
        return seedersComparison;
      }
      return right.sizeBytes.compareTo(left.sizeBytes);
    });
    return items;
  }

  Future<void> grabRelease({
    required String guid,
    required int indexerId,
  }) async {
    final request = http.Request(
      'POST',
      _serviceClient.buildUri('/api/v1/search'),
    )..headers.addAll(_headers);
    request.headers['content-type'] = 'application/json; charset=utf-8';
    request.body = jsonEncode(<String, Object?>{
      'guid': guid,
      'indexerId': indexerId,
    });
    final response = await _serviceClient.send(request);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _serviceClient.mapHttpError(response.statusCode, response.body);
    }
  }

  void close() => _serviceClient.close();
}
