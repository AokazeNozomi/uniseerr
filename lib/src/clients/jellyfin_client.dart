import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import 'internal_http_client.dart';

/// Media item returned by Jellyfin `/Items` for read-only ownership sync.
@immutable
final class JellyfinItem {
  JellyfinItem({
    required this.id,
    required this.name,
    required this.type,
    this.productionYear,
    Map<String, String> providerIds = const <String, String>{},
    required this.playbackUrl,
  }) : providerIds = Map<String, String>.unmodifiable(providerIds);

  final String id;
  final String name;
  final String type;
  final int? productionYear;
  final Map<String, String> providerIds;
  final String playbackUrl;
}

/// Read-only Jellyfin client for health checks, ownership sync, and deep links.
class JellyfinClient {
  JellyfinClient({
    required String baseUrl,
    required this._apiKey,
    String? publicUrl,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 30),
  }) : _client = InternalHttpClient(
         baseUrl: baseUrl,
         serviceName: 'Jellyfin',
         httpClient: httpClient,
         redactor: redactor,
         timeout: timeout,
       ),
       _publicBaseUri = publicUrl != null && publicUrl.trim().isNotEmpty
           ? InternalHttpClient.normalizeBaseUri(publicUrl)
           : InternalHttpClient.normalizeBaseUri(baseUrl) {
    _client.redactor.register(_apiKey);
  }

  final String _apiKey;
  final InternalHttpClient _client;
  final Uri _publicBaseUri;

  Map<String, String> get _headers => <String, String>{
    'Authorization': 'MediaBrowser Token="$_apiKey"',
  };

  /// Verifies API connectivity and authentication via `/System/Info`.
  Future<Map<String, Object?>> getSystemInfo() async {
    final decoded = await _client.sendJson(
      'GET',
      '/System/Info',
      headers: _headers,
    );
    if (decoded is Map<String, Object?>) {
      return decoded;
    }
    if (decoded is Map) {
      return Map<String, Object?>.from(decoded);
    }
    throw const UpstreamError('Expected JSON object from Jellyfin.');
  }

  /// Lists Movies and Series with external `ProviderIds` for ownership sync.
  Future<List<JellyfinItem>> listItems({
    List<String> includeItemTypes = const <String>['Movie', 'Series'],
    int startIndex = 0,
    int limit = 500,
  }) async {
    final decoded = await _client.sendJson(
      'GET',
      '/Items',
      headers: _headers,
      queryParameters: <String, Object?>{
        'Recursive': 'true',
        'Fields': 'ProviderIds',
        'IncludeItemTypes': includeItemTypes.join(','),
        'StartIndex': startIndex,
        'Limit': limit,
      },
    );
    if (decoded is! Map || decoded['Items'] is! List) {
      throw const UpstreamError('Expected Items array from Jellyfin.');
    }
    final items = <JellyfinItem>[];
    for (final entry in decoded['Items'] as List) {
      if (entry is! Map) {
        continue;
      }
      final map = Map<String, Object?>.from(entry);
      final id = map['Id'] as String?;
      if (id == null || id.isEmpty) {
        continue;
      }
      final rawProviderIds = map['ProviderIds'];
      final providerIds = <String, String>{
        if (rawProviderIds is Map)
          for (final pair in rawProviderIds.entries)
            if (pair.key is String && pair.value is String)
              (pair.key as String).toLowerCase(): (pair.value as String).trim(),
      };
      items.add(
        JellyfinItem(
          id: id,
          name: (map['Name'] as String?) ?? '',
          type: (map['Type'] as String?) ?? '',
          productionYear: map['ProductionYear'] as int?,
          providerIds: providerIds,
          playbackUrl: buildDetailsUrl(id),
        ),
      );
    }
    return items;
  }

  /// Builds a Jellyfin web UI deep link (`/web/index.html#!/details?id=...`).
  String buildDetailsUrl(String itemId) {
    final encodedId = Uri.encodeQueryComponent(itemId);
    final basePath = _publicBaseUri.path.endsWith('/')
        ? _publicBaseUri.path.substring(0, _publicBaseUri.path.length - 1)
        : _publicBaseUri.path;
    return _publicBaseUri
        .replace(
          path: '$basePath/web/index.html',
          fragment: '!/details?id=$encodedId',
        )
        .toString();
  }

  void close() => _client.close();
}
