import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import 'internal_http_client.dart';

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
  }) : _client = InternalHttpClient(
         baseUrl: baseUrl,
         serviceName: 'Shoko',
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
    final results = <ShokoSeries>[];
    for (final entry in decoded['List'] as List) {
      if (entry is! Map) {
        continue;
      }
      final map = Map<String, Object?>.from(entry);
      final ids = map['IDs'] is Map
          ? Map<String, Object?>.from(map['IDs'] as Map)
          : const <String, Object?>{};
      final id = ids['ID'];
      if (id is! int) {
        continue;
      }
      results.add(
        ShokoSeries(
          id: id,
          name: (map['Name'] as String?) ?? '',
          anidbId: ids['AniDB'] as int?,
          tvdbIds: _intList(ids['TvDB']),
          tmdbMovieIds: _extractTmdbIds(ids['TMDB'], 'Movie'),
          tmdbShowIds: _extractTmdbIds(ids['TMDB'], 'Show'),
          size: (map['Size'] as int?) ?? 0,
          playbackUrl: buildSeriesUrl(id),
        ),
      );
    }
    return results;
  }

  /// Builds a Shoko WebUI deep link (`/webui/collection/series/<seriesId>`).
  String buildSeriesUrl(int seriesId) => InternalHttpClient.buildPublicDeepLink(
    publicBaseUri: _publicBaseUri,
    segments: <String>['webui', 'collection', 'series', '$seriesId'],
  );

  void close() => _client.close();

  static List<int> _intList(Object? raw) {
    if (raw is! List) {
      return const <int>[];
    }
    return <int>[
      for (final entry in raw)
        if (entry is int) entry,
    ];
  }

  static List<int> _extractTmdbIds(Object? rawTmdb, String key) {
    if (rawTmdb is! Map) {
      return const <int>[];
    }
    return _intList(rawTmdb[key]);
  }
}
