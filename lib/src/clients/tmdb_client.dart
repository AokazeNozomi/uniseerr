import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import '../domain/media_identity.dart';

/// Read-only TMDB v3 discovery and metadata client over HTTPS.
///
/// Always sends `include_adult=false` unless `allowAdult` is explicitly `true`,
/// and filters returned entries through [AdultPolicy].
class TmdbClient {
  TmdbClient({
    required this._apiKey,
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
       _redactor = redactor ?? SecretRedactor() {
    if (_apiKey.trim().isEmpty) {
      throw ArgumentError.value(_apiKey, 'apiKey', 'Must not be empty.');
    }
    _redactor.register(_apiKey);
  }

  static const String _apiHost = 'api.themoviedb.org';
  static const String _baseUrl = 'https://api.themoviedb.org/3';
  static const String _imageBaseUrl = 'https://image.tmdb.org/t/p/w500';

  final String _apiKey;
  final http.Client _httpClient;
  final bool _ownsClient;
  final SecretRedactor _redactor;

  /// Discovers movies from TMDB `/discover/movie`.
  Future<List<CatalogItem>> discoverMovies({
    int page = 1,
    bool allowAdult = false,
    String? sortBy,
    int? withGenres,
    String? language,
  }) async {
    final json = await _getJson('/discover/movie', <String, String>{
      'page': '$page',
      'include_adult': allowAdult ? 'true' : 'false',
      if (sortBy != null && sortBy.isNotEmpty) 'sort_by': sortBy,
      if (withGenres != null) 'with_genres': '$withGenres',
      if (language != null && language.isNotEmpty) 'language': language,
    });
    return _parseResults(
      json,
      fallbackMediaType: MediaType.movie,
      allowAdult: allowAdult,
    );
  }

  /// Discovers TV series from TMDB `/discover/tv`.
  Future<List<CatalogItem>> discoverTv({
    int page = 1,
    bool allowAdult = false,
    String? sortBy,
    int? withGenres,
    String? language,
  }) async {
    final json = await _getJson('/discover/tv', <String, String>{
      'page': '$page',
      'include_adult': allowAdult ? 'true' : 'false',
      if (sortBy != null && sortBy.isNotEmpty) 'sort_by': sortBy,
      if (withGenres != null) 'with_genres': '$withGenres',
      if (language != null && language.isNotEmpty) 'language': language,
    });
    return _parseResults(
      json,
      fallbackMediaType: MediaType.tv,
      allowAdult: allowAdult,
    );
  }

  /// Fetches trending movies/TV from TMDB `/trending/{mediaType}/{timeWindow}`.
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
    final json = await _getJson(
      '/trending/$normalizedType/$normalizedWindow',
      <String, String>{
        'page': '$page',
        'include_adult': allowAdult ? 'true' : 'false',
      },
    );
    return _parseResults(
      json,
      fallbackMediaType: normalizedType == 'tv'
          ? MediaType.tv
          : MediaType.movie,
      allowAdult: allowAdult,
    );
  }

  /// Searches movies and TV shows via TMDB `/search/multi`.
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
    final json = await _getJson('/search/multi', <String, String>{
      'query': trimmed,
      'page': '$page',
      'include_adult': allowAdult ? 'true' : 'false',
      if (language != null && language.isNotEmpty) 'language': language,
    });
    return _parseResults(json, allowAdult: allowAdult);
  }

  /// Fetches detailed movie metadata from TMDB `/movie/{tmdbId}`.
  Future<CatalogDetail> getMovieDetail(
    int tmdbId, {
    bool allowAdult = false,
    String? language,
  }) async {
    final json = await _getJson('/movie/$tmdbId', <String, String>{
      'append_to_response': 'external_ids,credits',
      'include_adult': allowAdult ? 'true' : 'false',
      if (language != null && language.isNotEmpty) 'language': language,
    });
    final isAdult = json['adult'] == true;
    if (!AdultPolicy.canView(
      isAdult: isAdult,
      serverAllowAdult: allowAdult,
      userAllowAdult: allowAdult,
    )) {
      throw const ForbiddenError('Adult content is restricted.');
    }
    return _mapDetail(json, mediaType: MediaType.movie);
  }

  /// Fetches detailed TV series metadata from TMDB `/tv/{tmdbId}`.
  Future<CatalogDetail> getTvDetail(
    int tmdbId, {
    bool allowAdult = false,
    String? language,
  }) async {
    final json = await _getJson('/tv/$tmdbId', <String, String>{
      'append_to_response': 'external_ids,credits',
      'include_adult': allowAdult ? 'true' : 'false',
      if (language != null && language.isNotEmpty) 'language': language,
    });
    final isAdult = json['adult'] == true;
    if (!AdultPolicy.canView(
      isAdult: isAdult,
      serverAllowAdult: allowAdult,
      userAllowAdult: allowAdult,
    )) {
      throw const ForbiddenError('Adult content is restricted.');
    }
    return _mapDetail(json, mediaType: MediaType.tv);
  }

  /// Closes the underlying HTTP client when owned by this instance.
  void close() {
    if (_ownsClient) {
      _httpClient.close();
    }
  }

  Future<Map<String, Object?>> _getJson(
    String path,
    Map<String, String> queryParameters,
  ) async {
    final uri = Uri.parse('$_baseUrl$path').replace(
      queryParameters: <String, String>{'api_key': _apiKey, ...queryParameters},
    );
    final http.Response response;
    try {
      final request = http.Request('GET', uri)
        ..headers['accept'] = 'application/json';
      final streamed = await _httpClient.send(request);
      response = await http.Response.fromStream(streamed);
    } on DomainError {
      rethrow;
    } catch (error) {
      throw UpstreamError(
        'TMDB request failed: ${_redactor.redactString(error.toString())}',
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final safeBody = _redactor.redactString(response.body).trim();
      final message = safeBody.isEmpty
          ? 'HTTP ${response.statusCode} from TMDB.'
          : 'HTTP ${response.statusCode} from TMDB: $safeBody';
      if (response.statusCode == 404) {
        throw NotFoundError(message);
      }
      if (response.statusCode == 429) {
        throw RateLimitError(message);
      }
      throw UpstreamError(message);
    }
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, Object?>) {
        return decoded;
      }
      if (decoded is Map) {
        return Map<String, Object?>.from(decoded);
      }
    } on FormatException {
      throw const UpstreamError('TMDB returned invalid JSON.');
    }
    throw const UpstreamError('Expected JSON object from TMDB.');
  }

  List<CatalogItem> _parseResults(
    Map<String, Object?> json, {
    MediaType? fallbackMediaType,
    required bool allowAdult,
  }) {
    final rawResults = json['results'];
    if (rawResults is! List) {
      return const <CatalogItem>[];
    }
    final items = <CatalogItem>[];
    for (final entry in rawResults) {
      if (entry is! Map) {
        continue;
      }
      final map = Map<String, Object?>.from(entry);
      final mediaType = _resolveMediaType(map['media_type'], fallbackMediaType);
      if (mediaType == null) {
        continue;
      }
      final id = map['id'];
      if (id is! int) {
        continue;
      }
      final isAdult = map['adult'] == true;
      if (!AdultPolicy.canView(
        isAdult: isAdult,
        serverAllowAdult: allowAdult,
        userAllowAdult: allowAdult,
      )) {
        continue;
      }
      final title = _pickTitle(map);
      if (title == null) {
        continue;
      }
      final posterPath = map['poster_path'] as String?;
      items.add(
        CatalogItem(
          id: CanonicalMediaId(
            mediaType: mediaType,
            providerId: 'tmdb',
            externalId: '$id',
          ),
          title: title,
          subtitle: _pickOriginalTitle(map, title),
          overview: _nonEmpty(map['overview']),
          language: _nonEmpty(map['original_language']),
          contentRating: isAdult ? ContentRating.adult : ContentRating.safe,
          isAdult: isAdult,
          coverRef: posterPath != null && posterPath.startsWith('/')
              ? '$_imageBaseUrl$posterPath'
              : null,
          canonicalUrl: 'https://www.themoviedb.org/${mediaType.wireValue}/$id',
          releaseDate:
              _nonEmpty(map['release_date']) ??
              _nonEmpty(map['first_air_date']),
          metrics: <String, Object?>{
            if (map['vote_average'] is num) 'voteAverage': map['vote_average'],
            if (map['vote_count'] is num) 'voteCount': map['vote_count'],
            if (map['popularity'] is num) 'popularity': map['popularity'],
          },
        ),
      );
    }
    return items;
  }

  CatalogDetail _mapDetail(
    Map<String, Object?> json, {
    required MediaType mediaType,
  }) {
    final id = json['id'];
    if (id is! int) {
      throw const UpstreamError('TMDB detail response is missing numeric id.');
    }
    final title = _pickTitle(json) ?? 'Untitled ($id)';
    final isAdult = json['adult'] == true;
    final posterPath = json['poster_path'] as String?;
    final genres = <String>[];
    final rawGenres = json['genres'];
    if (rawGenres is List) {
      for (final entry in rawGenres) {
        if (entry is Map && entry['name'] is String) {
          genres.add(entry['name'] as String);
        }
      }
    }
    final creators = <String>[];
    final rawCreatedBy = json['created_by'];
    if (rawCreatedBy is List) {
      for (final entry in rawCreatedBy) {
        if (entry is Map && entry['name'] is String) {
          creators.add(entry['name'] as String);
        }
      }
    }
    final externalIds = <String, Object?>{'tmdbId': id};
    final rawExternalIds = json['external_ids'];
    if (rawExternalIds is Map) {
      final tvdbId = rawExternalIds['tvdb_id'];
      final imdbId = rawExternalIds['imdb_id'];
      if (tvdbId is int) {
        externalIds['tvdbId'] = tvdbId;
      }
      if (imdbId is String && imdbId.isNotEmpty) {
        externalIds['imdbId'] = imdbId;
      }
    } else if (json['imdb_id'] is String &&
        (json['imdb_id'] as String).isNotEmpty) {
      externalIds['imdbId'] = json['imdb_id'];
    }
    final rawRuntime = json['runtime'];
    final runtimeMinutes = rawRuntime is int ? rawRuntime : null;
    final unitCount = mediaType == MediaType.tv
        ? (json['number_of_episodes'] as int?)
        : 1;
    return CatalogDetail(
      id: CanonicalMediaId(
        mediaType: mediaType,
        providerId: 'tmdb',
        externalId: '$id',
      ),
      title: title,
      subtitle: _pickOriginalTitle(json, title),
      overview: _nonEmpty(json['overview']),
      creators: creators,
      tags: genres,
      language: _nonEmpty(json['original_language']),
      contentRating: isAdult ? ContentRating.adult : ContentRating.safe,
      isAdult: isAdult,
      coverRef: posterPath != null && posterPath.startsWith('/')
          ? '$_imageBaseUrl$posterPath'
          : null,
      canonicalUrl: 'https://www.themoviedb.org/${mediaType.wireValue}/$id',
      releaseDate:
          _nonEmpty(json['release_date']) ?? _nonEmpty(json['first_air_date']),
      metrics: <String, Object?>{
        if (json['vote_average'] is num) 'voteAverage': json['vote_average'],
        if (json['vote_count'] is num) 'voteCount': json['vote_count'],
        if (json['popularity'] is num) 'popularity': json['popularity'],
      },
      unitCount: unitCount,
      status: _nonEmpty(json['status']),
      runtimeMinutes: runtimeMinutes,
      externalIds: externalIds,
    );
  }

  static MediaType? _resolveMediaType(
    Object? rawMediaType,
    MediaType? fallback,
  ) {
    if (rawMediaType is String) {
      return switch (rawMediaType.trim().toLowerCase()) {
        'movie' => MediaType.movie,
        'tv' => MediaType.tv,
        _ => null,
      };
    }
    return fallback;
  }

  static String? _pickTitle(Map<String, Object?> json) =>
      _nonEmpty(json['title']) ?? _nonEmpty(json['name']);

  static String? _pickOriginalTitle(Map<String, Object?> json, String title) {
    final original =
        _nonEmpty(json['original_title']) ?? _nonEmpty(json['original_name']);
    if (original == null || original == title) {
      return null;
    }
    return original;
  }

  static String? _nonEmpty(Object? value) {
    if (value is String && value.trim().isNotEmpty) {
      return value.trim();
    }
    return null;
  }
}
