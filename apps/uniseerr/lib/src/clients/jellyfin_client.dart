import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Media item returned by Jellyfin `/Items` for read-only ownership sync.
@immutable
final class JellyfinItem {
  JellyfinItem({
    required this.id,
    required this.name,
    required this.type,
    this.productionYear,
    this.parentId,
    this.indexNumber,
    Map<String, String> providerIds = const <String, String>{},
    required this.playbackUrl,
  }) : providerIds = Map<String, String>.unmodifiable(providerIds);

  final String id;
  final String name;
  final String type;
  final int? productionYear;
  final String? parentId;
  final int? indexNumber;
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
  }) : _client = ServiceHttpClient(
         baseUrl: baseUrl,
         serviceName: 'Jellyfin',
         httpClient: httpClient,
         redactor: redactor,
         timeout: timeout,
       ),
       _publicBaseUri = publicUrl != null && publicUrl.trim().isNotEmpty
           ? ServiceHttpClient.normalizeServiceBaseUri(publicUrl)
           : ServiceHttpClient.normalizeServiceBaseUri(baseUrl) {
    _client.redactor.register(_apiKey);
  }

  final String _apiKey;
  final ServiceHttpClient _client;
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

  /// Lists Movies, Series, and Seasons with `ProviderIds`, `ParentId`, and
  /// `IndexNumber` for single-sweep ownership sync.
  Future<List<JellyfinItem>> listItems({
    List<String> includeItemTypes = const <String>['Movie', 'Series', 'Season'],
    int startIndex = 0,
    int limit = 500,
  }) async {
    final decoded = await _client.sendJson(
      'GET',
      '/Items',
      headers: _headers,
      queryParameters: <String, Object?>{
        'Recursive': 'true',
        'Fields': 'ProviderIds,ParentId,IndexNumber',
        'IncludeItemTypes': includeItemTypes.join(','),
        'StartIndex': startIndex,
        'Limit': limit,
      },
    );
    if (decoded is! Map || decoded['Items'] is! List) {
      throw const UpstreamError('Expected Items array from Jellyfin.');
    }
    final items = <JellyfinItem>[];
    for (final row in decoded['Items'] as List) {
      if (row is! Map || row['Id'] is! String) {
        continue;
      }
      final id = row['Id'] as String;
      final rawProviderIds = row['ProviderIds'];
      final providerIds = <String, String>{};
      if (rawProviderIds is Map) {
        for (final entry in rawProviderIds.entries) {
          if (entry.key is String && entry.value is String) {
            providerIds[(entry.key as String).toLowerCase()] =
                (entry.value as String).trim();
          }
        }
      }
      final rawParentId = row['ParentId'];
      final parentId = rawParentId is String && rawParentId.trim().isNotEmpty
          ? rawParentId.trim()
          : null;
      final rawIndexNumber = row['IndexNumber'];
      items.add(
        JellyfinItem(
          id: id,
          name: (row['Name'] as String?) ?? '',
          type: (row['Type'] as String?) ?? '',
          productionYear: row['ProductionYear'] as int?,
          parentId: parentId,
          indexNumber: rawIndexNumber is int ? rawIndexNumber : null,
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
