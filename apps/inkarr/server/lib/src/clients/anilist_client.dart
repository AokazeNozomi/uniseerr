import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:uniseerr_providers/uniseerr_providers.dart';

/// Read-only manga metadata returned by the public AniList GraphQL API.
@immutable
final class AniListMangaMetadata {
  const AniListMangaMetadata({
    required this.id,
    required this.title,
    this.englishTitle,
    this.romajiTitle,
    this.nativeTitle,
    this.description,
    this.authors = const <String>[],
    this.artists = const <String>[],
    this.tags = const <String>[],
    required this.isAdult,
    this.coverImageUrl,
    this.siteUrl,
    this.countryOfOrigin,
    this.chapters,
    this.volumes,
    this.startYear,
  });

  factory AniListMangaMetadata.fromExtension(Map<String, Object?> item) =>
      AniListMangaMetadata(
        id: int.parse(item['externalId']! as String),
        title: item['title']! as String,
        englishTitle: item['englishTitle'] as String?,
        romajiTitle: item['romajiTitle'] as String?,
        nativeTitle: item['nativeTitle'] as String?,
        description: item['description'] as String?,
        authors: (item['authors']! as List<Object?>).cast<String>(),
        artists: (item['artists']! as List<Object?>).cast<String>(),
        tags: (item['tags']! as List<Object?>).cast<String>(),
        isAdult: item['isAdult']! as bool,
        coverImageUrl: item['coverRef'] as String?,
        siteUrl: item['canonicalUrl'] as String?,
        countryOfOrigin: item['countryOfOrigin'] as String?,
        chapters: item['chapters'] as int?,
        volumes: item['volumes'] as int?,
        startYear: item['startYear'] as int?,
      );

  final int id;
  final String title;
  final String? englishTitle;
  final String? romajiTitle;
  final String? nativeTitle;
  final String? description;
  final List<String> authors;
  final List<String> artists;
  final List<String> tags;
  final bool isAdult;
  final String? coverImageUrl;
  final String? siteUrl;
  final String? countryOfOrigin;
  final int? chapters;
  final int? volumes;
  final int? startYear;

  /// Maps AniList `countryOfOrigin` (`JP`, `KR`, `CN`, `TW`) to ISO 639-1.
  String? get inferredLanguageIso => switch (countryOfOrigin?.toUpperCase()) {
    'JP' => 'ja',
    'KR' => 'ko',
    'CN' || 'TW' => 'zh',
    _ => null,
  };
}

/// Clean read-only AniList GraphQL client for manga search and metadata
/// hydration. Uses [PublicHttpClient] pinned strictly to `graphql.anilist.co`.
final class AniListClient {
  AniListClient({http.Client? httpClient, ProviderPool? providerPool})
    : _catalog = CatalogExtension(
        'anilist',
        'graphql.anilist.co',
        pool: providerPool,
        client: httpClient,
      );
  final CatalogExtension _catalog;

  Future<List<AniListMangaMetadata>> searchManga({
    required String query,
    int page = 1,
    int limit = 20,
  }) async {
    if (query.trim().isEmpty) {
      throw const ValidationError('Search query must not be empty.');
    }
    final rows = await _catalog.items('searchManga', {
      'search': query.trim(),
      'page': page < 1 ? 1 : page,
      'perPage': limit.clamp(1, 50),
    });
    return rows.map(AniListMangaMetadata.fromExtension).toList();
  }

  Future<AniListMangaMetadata?> fetchMangaById(int id) async {
    if (id <= 0) throw const ValidationError('ID must be positive.');
    final rows = await _catalog.items('mangaById', {'id': id});
    return rows.isEmpty
        ? null
        : AniListMangaMetadata.fromExtension(rows.single);
  }

  void close() => _catalog.close();
}
