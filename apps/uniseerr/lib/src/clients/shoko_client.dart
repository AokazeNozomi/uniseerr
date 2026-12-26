import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Series summary returned by Shoko Server v3 `/api/v3/Series`.
@immutable
final class ShokoSeries {
  ShokoSeries({
    required this.id,
    required this.name,
    this.anidbId,
    List<int> tvdbIds = const <int>[],
    List<int> tmdbMovieIds = const <int>[],
    List<int> tmdbShowIds = const <int>[],
    required this.size,
    required this.playbackUrl,
  }) : tvdbIds = List<int>.unmodifiable(tvdbIds),
       tmdbMovieIds = List<int>.unmodifiable(tmdbMovieIds),
       tmdbShowIds = List<int>.unmodifiable(tmdbShowIds);

  final int id;
  final String name;
  final int? anidbId;
  final List<int> tvdbIds;
  final List<int> tmdbMovieIds;
  final List<int> tmdbShowIds;
  final int size;
  final String playbackUrl;
}

/// Read-only Shoko Server v3 client for ownership sync and deep links.
class ShokoClient {
  ShokoClient({
    required String baseUrl,
    required this._apiKey,
    String? publicUrl,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 30),
  }) : _client = ServiceHttpClient(
         baseUrl: baseUrl,
         serviceName: 'Shoko',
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

  Map<String, String> get _headers => <String, String>{'apikey': _apiKey};

  /// Verifies API connectivity and authentication via `/api/v3/User/Current`.
  Future<Map<String, Object?>> getCurrentUser() async {
    final decoded = await _client.sendJson(
      'GET',
      '/api/v3/User/Current',
      headers: _headers,
    );
    if (decoded is Map<String, Object?>) {
      return decoded;
    }
    if (decoded is Map) {
      return Map<String, Object?>.from(decoded);
    }
    throw const UpstreamError('Expected JSON object from Shoko.');
  }

  /// Lists series from Shoko v3 `/api/v3/Series` (capped at `pageSize <= 100`).
  Future<List<ShokoSeries>> listSeries({
    int page = 1,
    int pageSize = 100,
  }) async {
    final clampedPageSize = pageSize.clamp(1, 100);
    final decoded = await _client.sendJson(
      'GET',
      '/api/v3/Series',
      headers: _headers,
      queryParameters: <String, Object?>{
        'page': page,
        'pageSize': clampedPageSize,
        'includeMissing': 'false',
      },
    );
    if (decoded is! Map || decoded['List'] is! List) {
      throw const UpstreamError('Expected List array from Shoko.');
    }
    final items = <ShokoSeries>[];
    for (final row in decoded['List'] as List) {
      if (row is! Map) {
        continue;
      }
      final ids = row['IDs'];
      if (ids is! Map || ids['ID'] is! int) {
        continue;
      }
      final id = ids['ID'] as int;
      final tmdb = ids['TMDB'] is Map ? ids['TMDB'] as Map : null;
      items.add(
        ShokoSeries(
          id: id,
          name: (row['Name'] as String?) ?? '',
          anidbId: ids['AniDB'] as int?,
          tvdbIds: _intList(ids['TvDB']),
          tmdbMovieIds: _intList(tmdb?['Movie']),
          tmdbShowIds: _intList(tmdb?['Show']),
          size: (row['Size'] as int?) ?? 0,
          playbackUrl: buildSeriesUrl(id),
        ),
      );
    }
    return items;
  }

  static List<int> _intList(Object? value) {
    if (value is! List) {
      return const <int>[];
    }
    return <int>[
      for (final item in value)
        if (item is int) item,
    ];
  }

  /// Builds a Shoko WebUI deep link (`/webui/collection/series/<seriesId>`).
  String buildSeriesUrl(int seriesId) => ServiceHttpClient.buildPublicDeepLink(
    publicBaseUri: _publicBaseUri,
    segments: <String>['webui', 'collection', 'series', '$seriesId'],
  );

  void close() => _client.close();
}
