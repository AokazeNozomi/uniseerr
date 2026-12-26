import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import 'internal_http_client.dart';
import 'service_extension.dart';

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
    final decoded = await _client.invoke('komga', 'status', _headers);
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
    final rows = await _client.invoke('komga', 'library', _headers, {
      'page': page,
      'size': size,
    });
    return [
      for (final row in (rows! as List<Object?>).cast<Map<String, Object?>>())
        KomgaSeries(
          id: row['id']! as String,
          name: row['name']! as String,
          libraryId: row['libraryId']! as String,
          oneshot: row['oneshot']! as bool,
          booksCount: row['booksCount']! as int,
          tags: (row['tags']! as List<Object?>).cast<String>(),
          links: (row['links']! as Map<String, Object?>).cast<String, String>(),
          playbackUrl: buildSeriesUrl(
            row['id']! as String,
            oneshot: row['oneshot']! as bool,
          ),
        ),
    ];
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
