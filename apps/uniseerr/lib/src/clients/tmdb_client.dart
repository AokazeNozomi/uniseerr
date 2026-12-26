import 'package:http/http.dart' as http;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import '../domain/media_identity.dart';
import 'catalog_provider.dart';

/// Read-only TMDB v3 discovery and metadata client over HTTPS.
///
/// Always sends `include_adult=false` unless `allowAdult` is explicitly `true`,
/// and filters returned entries through [AdultPolicy].
class TmdbClient extends CatalogProvider {
  TmdbClient({
    required String apiKey,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 20),
  }) : super(
         CatalogExtension(
           'tmdb',
           'api.themoviedb.org',
           client: httpClient,
           timeout: timeout,
           redactor: redactor,
           querySecret: apiKey,
         ),
       ) {
    if (apiKey.trim().isEmpty) {
      throw ArgumentError('API key must not be empty.');
    }
  }
  Future<List<CatalogItem>> discoverMovies({
    int page = 1,
    bool allowAdult = false,
    String? sortBy,
    int? withGenres,
    String? language,
  }) async {
    return list('discover', {
      'page': page,
      'allowAdult': allowAdult,
      'sortBy': sortBy,
      'withGenres': withGenres,
      'language': language,
      'mediaType': 'movie',
    }, allowAdult);
  }

  Future<List<CatalogItem>> discoverTv({
    int page = 1,
    bool allowAdult = false,
    String? sortBy,
    int? withGenres,
    String? language,
  }) async {
    return list('discover', {
      'page': page,
      'allowAdult': allowAdult,
      'sortBy': sortBy,
      'withGenres': withGenres,
      'language': language,
      'mediaType': 'tv',
    }, allowAdult);
  }

  Future<List<CatalogItem>> trending({
    String mediaType = 'all',
    String timeWindow = 'week',
    int page = 1,
    bool allowAdult = false,
  }) async {
    final normalizedType = mediaType.trim().toLowerCase();
    final normalizedWindow = timeWindow.trim().toLowerCase();
    if (!const <String>{'all', 'movie', 'tv'}.contains(normalizedType)) {
      throw ValidationError(
        'Unsupported TMDB trending mediaType "$mediaType".',
      );
    }
    if (!const <String>{'day', 'week'}.contains(normalizedWindow)) {
      throw ValidationError(
        'Unsupported TMDB trending timeWindow "$timeWindow".',
      );
    }
    return list('trending', {
      'page': page,
      'allowAdult': allowAdult,
      'timeWindow': normalizedWindow,
      'mediaType': normalizedType,
    }, allowAdult);
  }

  Future<List<CatalogItem>> searchMulti({
    required String query,
    int page = 1,
    bool allowAdult = false,
    String? language,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      return const <CatalogItem>[];
    }
    return list('search', {
      'query': trimmed,
      'page': page,
      'allowAdult': allowAdult,
      'language': language,
    }, allowAdult);
  }

  Future<CatalogDetail> getMovieDetail(
    int tmdbId, {
    bool allowAdult = false,
    String? language,
  }) async {
    return detail({
      'id': tmdbId,
      'allowAdult': allowAdult,
      'language': language,
      'mediaType': 'movie',
    }, allowAdult);
  }

  Future<CatalogDetail> getTvDetail(
    int tmdbId, {
    bool allowAdult = false,
    String? language,
  }) async {
    return detail({
      'id': tmdbId,
      'allowAdult': allowAdult,
      'language': language,
      'mediaType': 'tv',
    }, allowAdult);
  }
}
