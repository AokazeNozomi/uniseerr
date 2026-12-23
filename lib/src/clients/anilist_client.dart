import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import '../domain/media_identity.dart';

/// Read-only AniList GraphQL client supporting both `ANIME` and `MANGA`.
///
/// Always passes `isAdult: false` to AniList when `allowAdult` is `false` and
/// filters returned records through [AdultPolicy].
class AniListClient {
  AniListClient({
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 20),
  }) : _httpClient =
           httpClient ??
           PublicHttpClient(
             httpsOnly: true,
             allowedHosts: const <String>{_apiHost},
             exactHostOnly: true,
             timeout: timeout,
           ),
       _ownsClient = httpClient == null,
       _redactor = redactor ?? SecretRedactor();

  static const String _apiHost = 'graphql.anilist.co';
  static const String _endpoint = 'https://graphql.anilist.co';

  static const String _mediaFields = '''
    id
    idMal
    type
    siteUrl
    isAdult
    title { romaji english native }
    description(asHtml: false)
    genres
    status
    averageScore
    popularity
    episodes
    chapters
    duration
    seasonYear
    startDate { year month day }
    coverImage { extraLarge large }
    studios(isMain: true) { nodes { name } }
    staff(perPage: 5) { nodes { name { full } } }
  ''';

  final http.Client _httpClient;
  final bool _ownsClient;
  final SecretRedactor _redactor;

  /// Discovers anime or manga via AniList GraphQL.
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
    const query =
        '''
      query DiscoverMedia(
        \$page: Int,
        \$perPage: Int,
        \$type: MediaType,
        \$sort: [MediaSort],
        \$isAdult: Boolean,
        \$genre: String,
        \$season: MediaSeason,
        \$seasonYear: Int
      ) {
        Page(page: \$page, perPage: \$perPage) {
          media(
            type: \$type,
            sort: \$sort,
            isAdult: \$isAdult,
            genre: \$genre,
            season: \$season,
            seasonYear: \$seasonYear
          ) {
            $_mediaFields
          }
        }
      }
    ''';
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
    final data = await _postGraphQl(query, variables);
    return _parseMediaPage(data, mediaType: mediaType, allowAdult: allowAdult);
  }

  /// Searches anime or manga on AniList GraphQL.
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
    const graphQlQuery =
        '''
      query SearchMedia(
        \$page: Int,
        \$perPage: Int,
        \$type: MediaType,
        \$search: String,
        \$isAdult: Boolean
      ) {
        Page(page: \$page, perPage: \$perPage) {
          media(
            type: \$type,
            search: \$search,
            sort: [SEARCH_MATCH],
            isAdult: \$isAdult
          ) {
            $_mediaFields
          }
        }
      }
    ''';
    final variables = <String, Object?>{
      'page': page,
      'perPage': perPage,
      'type': anilistType,
      'search': trimmed,
      if (!allowAdult) 'isAdult': false,
    };
    final data = await _postGraphQl(graphQlQuery, variables);
    return _parseMediaPage(data, mediaType: mediaType, allowAdult: allowAdult);
  }

  /// Fetches full detail for a single AniList anime or manga record.
  Future<CatalogDetail> getMediaDetail({
    required MediaType mediaType,
    required int anilistId,
    bool allowAdult = false,
  }) async {
    final anilistType = _toAniListType(mediaType);
    const graphQlQuery =
        '''
      query GetMedia(\$id: Int, \$type: MediaType) {
        Media(id: \$id, type: \$type) {
          $_mediaFields
        }
      }
    ''';
    final data = await _postGraphQl(graphQlQuery, <String, Object?>{
      'id': anilistId,
      'type': anilistType,
    });
    final rawMedia = data['Media'];
    if (rawMedia is! Map) {
      throw NotFoundError('AniList $anilistType $anilistId was not found.');
    }
    final media = Map<String, Object?>.from(rawMedia);
    final isAdult = media['isAdult'] == true;
    if (!AdultPolicy.canView(
      isAdult: isAdult,
      serverAllowAdult: allowAdult,
      userAllowAdult: allowAdult,
    )) {
      throw const ForbiddenError('Adult content is restricted.');
    }
    return _mapDetail(media, mediaType: mediaType);
  }

  /// Closes the underlying HTTP client if owned by this instance.
  void close() {
    if (_ownsClient) {
      _httpClient.close();
    }
  }

  Future<Map<String, Object?>> _postGraphQl(
    String query,
    Map<String, Object?> variables,
  ) async {
    final request = http.Request('POST', Uri.parse(_endpoint))
      ..headers['content-type'] = 'application/json; charset=utf-8'
      ..headers['accept'] = 'application/json'
      ..body = jsonEncode(<String, Object?>{
        'query': query,
        'variables': variables,
      });
    final http.Response response;
    try {
      final streamed = await _httpClient.send(request);
      response = await http.Response.fromStream(streamed);
    } on DomainError {
      rethrow;
    } catch (error) {
      throw UpstreamError(
        'AniList request failed: ${_redactor.redactString(error.toString())}',
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final safeBody = _redactor.redactString(response.body).trim();
      final message = safeBody.isEmpty
          ? 'HTTP ${response.statusCode} from AniList.'
          : 'HTTP ${response.statusCode} from AniList: $safeBody';
      if (response.statusCode == 429) {
        throw RateLimitError(message);
      }
      throw UpstreamError(message);
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      throw const UpstreamError('AniList returned invalid JSON.');
    }
    if (decoded is! Map) {
      throw const UpstreamError('Expected JSON object from AniList.');
    }
    final envelope = Map<String, Object?>.from(decoded);
    final errors = envelope['errors'];
    if (errors is List && errors.isNotEmpty) {
      final first = errors.first;
      final message = first is Map && first['message'] is String
          ? first['message'] as String
          : 'GraphQL error from AniList.';
      throw UpstreamError(_redactor.redactString(message));
    }
    final data = envelope['data'];
    if (data is Map<String, Object?>) {
      return data;
    }
    if (data is Map) {
      return Map<String, Object?>.from(data);
    }
    throw const UpstreamError('AniList response is missing data.');
  }

  List<CatalogItem> _parseMediaPage(
    Map<String, Object?> data, {
    required MediaType mediaType,
    required bool allowAdult,
  }) {
    final page = data['Page'];
    if (page is! Map) {
      return const <CatalogItem>[];
    }
    final rawMedia = page['media'];
    if (rawMedia is! List) {
      return const <CatalogItem>[];
    }
    final items = <CatalogItem>[];
    for (final entry in rawMedia) {
      if (entry is! Map) {
        continue;
      }
      final media = Map<String, Object?>.from(entry);
      final isAdult = media['isAdult'] == true;
      if (!AdultPolicy.canView(
        isAdult: isAdult,
        serverAllowAdult: allowAdult,
        userAllowAdult: allowAdult,
      )) {
        continue;
      }
      items.add(_mapDetail(media, mediaType: mediaType).toSummary());
    }
    return items;
  }

  CatalogDetail _mapDetail(
    Map<String, Object?> media, {
    required MediaType mediaType,
  }) {
    final id = media['id'];
    if (id is! int) {
      throw const UpstreamError('AniList media entry is missing numeric id.');
    }
    final titleMap = media['title'] is Map
        ? Map<String, Object?>.from(media['title'] as Map)
        : const <String, Object?>{};
    final english = _nonEmpty(titleMap['english']);
    final romaji = _nonEmpty(titleMap['romaji']);
    final nativeTitle = _nonEmpty(titleMap['native']);
    final title = english ?? romaji ?? nativeTitle ?? 'Untitled ($id)';
    final subtitle = romaji != null && romaji != title
        ? romaji
        : (nativeTitle != null && nativeTitle != title ? nativeTitle : null);

    final isAdult = media['isAdult'] == true;
    final coverMap = media['coverImage'] is Map
        ? Map<String, Object?>.from(media['coverImage'] as Map)
        : const <String, Object?>{};
    final coverRef =
        _nonEmpty(coverMap['extraLarge']) ?? _nonEmpty(coverMap['large']);
    final genres = <String>[
      if (media['genres'] is List)
        for (final genre in media['genres'] as List)
          if (genre is String && genre.trim().isNotEmpty) genre.trim(),
    ];
    final creators = _extractCreators(media);
    final siteUrl = _nonEmpty(media['siteUrl']);
    final canonicalUrl =
        siteUrl != null &&
            validateStrictPublicHttpUrl(siteUrl, httpsOnly: true) != null
        ? siteUrl
        : 'https://anilist.co/${mediaType.wireValue}/$id';
    final externalIds = <String, Object?>{
      'anilistId': id,
      if (media['idMal'] is int) 'malId': media['idMal'],
    };
    return CatalogDetail(
      id: CanonicalMediaId(
        mediaType: mediaType,
        providerId: 'anilist',
        externalId: '$id',
      ),
      title: title,
      subtitle: subtitle,
      overview: _nonEmpty(media['description']),
      creators: creators,
      tags: genres,
      contentRating: isAdult ? ContentRating.adult : ContentRating.safe,
      isAdult: isAdult,
      coverRef: coverRef,
      canonicalUrl: canonicalUrl,
      releaseDate: _formatStartDate(media['startDate'], media['seasonYear']),
      metrics: <String, Object?>{
        if (media['averageScore'] is num) 'averageScore': media['averageScore'],
        if (media['popularity'] is num) 'popularity': media['popularity'],
      },
      unitCount: mediaType == MediaType.anime
          ? (media['episodes'] as int?)
          : (media['chapters'] as int?),
      status: _nonEmpty(media['status']),
      runtimeMinutes: media['duration'] as int?,
      externalIds: externalIds,
    );
  }

  static List<String> _extractCreators(Map<String, Object?> media) {
    final creators = <String>[];
    final studios = media['studios'];
    if (studios is Map && studios['nodes'] is List) {
      for (final node in studios['nodes'] as List) {
        if (node is Map && node['name'] is String) {
          creators.add(node['name'] as String);
        }
      }
    }
    if (creators.isEmpty) {
      final staff = media['staff'];
      if (staff is Map && staff['nodes'] is List) {
        for (final node in staff['nodes'] as List) {
          if (node is Map && node['name'] is Map) {
            final full = (node['name'] as Map)['full'];
            if (full is String && full.trim().isNotEmpty) {
              creators.add(full.trim());
            }
          }
        }
      }
    }
    return creators;
  }

  static String? _formatStartDate(Object? rawDate, Object? seasonYear) {
    if (rawDate is Map) {
      final year = rawDate['year'];
      final month = rawDate['month'];
      final day = rawDate['day'];
      if (year is int) {
        final paddedMonth = month is int
            ? '-${month.toString().padLeft(2, '0')}'
            : '';
        final paddedDay = (month is int && day is int)
            ? '-${day.toString().padLeft(2, '0')}'
            : '';
        return '$year$paddedMonth$paddedDay';
      }
    }
    return seasonYear is int ? '$seasonYear' : null;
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

  static String? _nonEmpty(Object? value) {
    if (value is String && value.trim().isNotEmpty) {
      return value.trim();
    }
    return null;
  }
}
