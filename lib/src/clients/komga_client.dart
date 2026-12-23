import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import 'internal_http_client.dart';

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
  }) : _client = InternalHttpClient(
         baseUrl: baseUrl,
         serviceName: 'Komga',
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
    final seriesList = <KomgaSeries>[];
    for (final entry in decoded['content'] as List) {
      if (entry is! Map) {
        continue;
      }
      final map = Map<String, Object?>.from(entry);
      final id = map['id'] as String?;
      if (id == null || id.isEmpty) {
        continue;
      }
      final oneshot = map['oneshot'] == true;
      final metadata = map['metadata'] is Map
          ? Map<String, Object?>.from(map['metadata'] as Map)
          : const <String, Object?>{};
      final tags = <String>[
        if (metadata['tags'] is List)
          for (final tag in metadata['tags'] as List)
            if (tag is String && tag.trim().isNotEmpty) tag.trim(),
      ];
      final links = <String, String>{};
      if (metadata['links'] is List) {
        for (final rawLink in metadata['links'] as List) {
          if (rawLink is Map &&
              rawLink['label'] is String &&
              rawLink['url'] is String) {
            links[(rawLink['label'] as String).trim().toLowerCase()] =
                (rawLink['url'] as String).trim();
          }
        }
      }
      seriesList.add(
        KomgaSeries(
          id: id,
          name:
              (metadata['title'] as String?) ?? (map['name'] as String?) ?? '',
          libraryId: (map['libraryId'] as String?) ?? '',
          oneshot: oneshot,
          booksCount: (map['booksCount'] as int?) ?? 0,
          tags: tags,
          links: links,
          playbackUrl: buildSeriesUrl(id, oneshot: oneshot),
        ),
      );
    }
    return seriesList;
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
    return InternalHttpClient.buildPublicDeepLink(
      publicBaseUri: _publicBaseUri,
      segments: <String>['series', seriesId],
    );
  }

  /// Builds a Komga book reader deep link (`/book/<bookId>`).
  String buildBookUrl(String bookId) => InternalHttpClient.buildPublicDeepLink(
    publicBaseUri: _publicBaseUri,
    segments: <String>['book', bookId],
  );

  /// Builds a Komga oneshot reader deep link (`/oneshot/<seriesId>`).
  String buildOneshotUrl(String seriesId) =>
      InternalHttpClient.buildPublicDeepLink(
        publicBaseUri: _publicBaseUri,
        segments: <String>['oneshot', seriesId],
      );

  void close() => _client.close();
}
