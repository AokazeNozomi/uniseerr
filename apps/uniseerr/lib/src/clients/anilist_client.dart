import 'package:http/http.dart' as http;
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:uniseerr_providers/uniseerr_providers.dart';

import '../domain/media_identity.dart';
import 'catalog_provider.dart';

/// Read-only AniList GraphQL client supporting both `ANIME` and `MANGA`.
///
/// Always passes `isAdult: false` to AniList when `allowAdult` is `false` and
/// filters returned records through [AdultPolicy].
class AniListClient extends CatalogProvider {
  AniListClient({
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 20),
  }) : super(
         CatalogExtension(
           'anilist',
           'graphql.anilist.co',
           client: httpClient,
           timeout: timeout,
           redactor: redactor,
         ),
       );
  Future<List<CatalogItem>> discover({
    required MediaType mediaType,
    int page = 1,
    int perPage = 24,
    bool allowAdult = false,
    List<String> sort = const <String>['POPULARITY_DESC'],
    String? genre,
    String? season,
    int? seasonYear,
  }) async {
    final anilistType = _toAniListType(mediaType);
    final variables = <String, Object?>{
      'page': page,
      'perPage': perPage,
      'type': anilistType,
      'sort': sort,
      if (!allowAdult) 'isAdult': false,
      if (genre != null && genre.trim().isNotEmpty) 'genre': genre.trim(),
      if (season != null && season.trim().isNotEmpty)
        'season': season.trim().toUpperCase(),
      'seasonYear': ?seasonYear,
    };
    return list('discover', variables, allowAdult);
  }

  Future<List<CatalogItem>> search({
    required MediaType mediaType,
    required String query,
    int page = 1,
    int perPage = 24,
    bool allowAdult = false,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      return const <CatalogItem>[];
    }
    final anilistType = _toAniListType(mediaType);
    final variables = <String, Object?>{
      'page': page,
      'perPage': perPage,
      'type': anilistType,
      'search': trimmed,
      if (!allowAdult) 'isAdult': false,
    };
    return list('search', variables, allowAdult);
  }

  Future<CatalogDetail> getMediaDetail({
    required MediaType mediaType,
    required int anilistId,
    bool allowAdult = false,
  }) async {
    final anilistType = _toAniListType(mediaType);
    return detail({'id': anilistId, 'type': anilistType}, allowAdult);
  }

  static String _toAniListType(MediaType mediaType) {
    return switch (mediaType) {
      MediaType.anime => 'ANIME',
      MediaType.manga => 'MANGA',
      _ => throw ValidationError(
        'AniList only supports anime and manga media types (got "${mediaType.wireValue}").',
      ),
    };
  }
}
