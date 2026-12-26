import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Series summary returned by Komga `/api/v1/series` for ownership sync.
@immutable
final class KomgaSeries {
  KomgaSeries({
    required this.id,
    required this.name,
    required this.libraryId,
    required this.oneshot,
    required this.booksCount,
    List<String> tags = const <String>[],
    Map<String, String> links = const <String, String>{},
    required this.playbackUrl,
  }) : tags = List<String>.unmodifiable(tags),
       links = Map<String, String>.unmodifiable(links);

  final String id;
  final String name;
  final String libraryId;
  final bool oneshot;
  final int booksCount;
  final List<String> tags;
  final Map<String, String> links;
  final String playbackUrl;
}

/// Read-only Komga client for health checks, ownership sync, and deep links.
class KomgaClient {
  KomgaClient({
    required String baseUrl,
    required this._apiKey,
    String? publicUrl,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 30),
  }) : _client = ServiceHttpClient(
         baseUrl: baseUrl,
         serviceName: 'Komga',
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

  Map<String, String> get _headers => <String, String>{'X-API-Key': _apiKey};

  /// Verifies API connectivity and authentication via `/api/v2/users/me`.
  Future<Map<String, Object?>> getUserMe() async {
    final decoded = await _client.sendJson(
      'GET',
      '/api/v2/users/me',
      headers: _headers,
    );
    if (decoded is Map<String, Object?>) {
      return decoded;
    }
    if (decoded is Map) {
      return Map<String, Object?>.from(decoded);
    }
    throw const UpstreamError('Expected JSON object from Komga.');
  }

  /// Lists Komga series entries for read-only ownership synchronization.
  Future<List<KomgaSeries>> listSeries({int page = 0, int size = 200}) async {
    final decoded = await _client.sendJson(
      'GET',
      '/api/v1/series',
      headers: _headers,
      queryParameters: <String, Object?>{'page': page, 'size': size},
    );
    if (decoded is! Map || decoded['content'] is! List) {
      throw const UpstreamError('Expected content array from Komga.');
    }
    final items = <KomgaSeries>[];
    for (final row in decoded['content'] as List) {
      if (row is! Map || row['id'] is! String) {
        continue;
      }
      final id = row['id'] as String;
      final metadata = row['metadata'] is Map ? row['metadata'] as Map : null;
      final rawLinks = metadata?['links'];
      final links = <String, String>{};
      if (rawLinks is List) {
        for (final entry in rawLinks) {
          if (entry is Map &&
              entry['label'] is String &&
              entry['url'] is String) {
            links[(entry['label'] as String).trim().toLowerCase()] =
                (entry['url'] as String).trim();
          }
        }
      }
      final rawTags = metadata?['tags'];
      final tags = <String>[
        if (rawTags is List)
          for (final tag in rawTags)
            if (tag is String && tag.trim().isNotEmpty) tag.trim(),
      ];
      final oneshot = row['oneshot'] == true;
      items.add(
        KomgaSeries(
          id: id,
          name:
              (metadata?['title'] as String?) ?? (row['name'] as String?) ?? '',
          libraryId: (row['libraryId'] as String?) ?? '',
          oneshot: oneshot,
          booksCount: (row['booksCount'] as int?) ?? 0,
          tags: tags,
          links: links,
          playbackUrl: buildSeriesUrl(id, oneshot: oneshot),
        ),
      );
    }
    return items;
  }

  /// Builds a Komga reader deep link (`/oneshot/<id>`, `/book/<bookId>`, or
  /// `/series/<id>`).
  String buildSeriesUrl(
    String seriesId, {
    bool oneshot = false,
    String? firstBookId,
  }) {
    if (oneshot) {
      return buildOneshotUrl(seriesId);
    }
    if (firstBookId != null && firstBookId.isNotEmpty) {
      return buildBookUrl(firstBookId);
    }
    return ServiceHttpClient.buildPublicDeepLink(
      publicBaseUri: _publicBaseUri,
      segments: <String>['series', seriesId],
    );
  }

  /// Builds a Komga book reader deep link (`/book/<bookId>`).
  String buildBookUrl(String bookId) => ServiceHttpClient.buildPublicDeepLink(
    publicBaseUri: _publicBaseUri,
    segments: <String>['book', bookId],
  );

  /// Builds a Komga oneshot reader deep link (`/oneshot/<seriesId>`).
  String buildOneshotUrl(String seriesId) =>
      ServiceHttpClient.buildPublicDeepLink(
        publicBaseUri: _publicBaseUri,
        segments: <String>['oneshot', seriesId],
      );

  void close() => _client.close();
}
