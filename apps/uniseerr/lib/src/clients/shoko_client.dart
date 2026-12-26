import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import 'internal_http_client.dart';
import 'service_extension.dart';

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
    final decoded = await _client.invoke('shoko', 'status', _headers);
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
    final rows = await _client.invoke('shoko', 'library', _headers, {
      'page': page,
      'pageSize': clampedPageSize,
    });
    return [
      for (final row in (rows! as List<Object?>).cast<Map<String, Object?>>())
        ShokoSeries(
          id: row['id']! as int,
          name: row['name']! as String,
          anidbId: row['anidbId'] as int?,
          tvdbIds: (row['tvdb']! as List<Object?>).cast<int>(),
          tmdbMovieIds: (row['movies']! as List<Object?>).cast<int>(),
          tmdbShowIds: (row['shows']! as List<Object?>).cast<int>(),
          size: row['size']! as int,
          playbackUrl: buildSeriesUrl(row['id']! as int),
        ),
    ];
  }

  /// Builds a Shoko WebUI deep link (`/webui/collection/series/<seriesId>`).
  String buildSeriesUrl(int seriesId) => InternalHttpClient.buildPublicDeepLink(
    publicBaseUri: _publicBaseUri,
    segments: <String>['webui', 'collection', 'series', '$seriesId'],
  );

  void close() => _client.close();
}
