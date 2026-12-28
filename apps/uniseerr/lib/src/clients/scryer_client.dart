import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Title record returned by Scryer GraphQL `titles` query.
@immutable
final class ScryerTitle {
  ScryerTitle({
    required this.id,
    required this.name,
    required this.facet,
    required this.monitored,
    this.tvdbId,
    this.tmdbId,
    this.imdbId,
    this.anilistId,
    this.malId,
    this.year,
    this.sizeBytes,
    this.episodesOnDisk,
    this.episodesOwned,
    this.episodesTotal,
    Map<String, List<String>> externalIdsBySource =
        const <String, List<String>>{},
  }) : externalIdsBySource = Map<String, List<String>>.unmodifiable(
         <String, List<String>>{
           for (final entry in externalIdsBySource.entries)
             entry.key: List<String>.unmodifiable(entry.value),
         },
       );

  factory ScryerTitle.fromJson(Map<String, Object?> json) {
    final bySource = <String, List<String>>{};
    final rawExternalIds = json['externalIds'];
    if (rawExternalIds is List) {
      for (final entry in rawExternalIds) {
        if (entry is! Map) {
          continue;
        }
        final source = (entry['source'] as String?)?.trim().toLowerCase();
        final value = (entry['value'] as String?)?.trim();
        if (source == null ||
            source.isEmpty ||
            value == null ||
            value.isEmpty) {
          continue;
        }
        final values = bySource.putIfAbsent(source, () => <String>[]);
        if (!values.contains(value)) {
          values.add(value);
        }
      }
    }
    String? pickId(String source, String legacyKey) {
      final fromList = bySource[source];
      if (fromList != null && fromList.isNotEmpty) {
        return fromList.first;
      }
      final legacy = json[legacyKey];
      return legacy is String && legacy.trim().isNotEmpty
          ? legacy.trim()
          : null;
    }

    int? parseOptionalInt(Object? raw) {
      if (raw is int) {
        return raw;
      }
      if (raw is num) {
        return raw.toInt();
      }
      if (raw is String) {
        return int.tryParse(raw.trim());
      }
      return null;
    }

    return ScryerTitle(
      id: (json['id'] as String?) ?? '',
      name: (json['name'] as String?) ?? '',
      facet: (json['facet'] as String?) ?? '',
      monitored: json['monitored'] == true,
      tvdbId: pickId('tvdb', 'tvdbId'),
      tmdbId: pickId('tmdb', 'tmdbId'),
      imdbId: (json['imdbId'] as String?)?.trim().isNotEmpty == true
          ? (json['imdbId'] as String).trim()
          : pickId('imdb', 'imdbId'),
      anilistId: pickId('anilist', 'anilistId'),
      malId: pickId('mal', 'malId'),
      year: parseOptionalInt(json['year']),
      sizeBytes: parseOptionalInt(json['sizeBytes']),
      episodesOnDisk: parseOptionalInt(json['episodesOnDisk']),
      episodesOwned: parseOptionalInt(json['episodesOwned']),
      episodesTotal: parseOptionalInt(json['episodesTotal']),
      externalIdsBySource: bySource,
    );
  }

  final String id;
  final String name;
  final String facet;
  final bool monitored;
  final String? tvdbId;
  final String? tmdbId;
  final String? imdbId;
  final String? anilistId;
  final String? malId;
  final int? year;
  final int? sizeBytes;
  final int? episodesOnDisk;
  final int? episodesOwned;
  final int? episodesTotal;
  final Map<String, List<String>> externalIdsBySource;

  /// Whether Scryer reports actual downloaded/owned files on disk for this title.
  bool get hasFiles =>
      (sizeBytes != null && sizeBytes! > 0) ||
      (episodesOnDisk != null && episodesOnDisk! > 0) ||
      (episodesOwned != null && episodesOwned! > 0);
}

/// Paginated response wrapper for Scryer's `TitleCatalogPayload`.
@immutable
final class ScryerTitlePage {
  ScryerTitlePage({
    required List<ScryerTitle> items,
    required this.hasMore,
    required this.totalCount,
  }) : items = List<ScryerTitle>.unmodifiable(items);

  final List<ScryerTitle> items;
  final bool hasMore;
  final int totalCount;
}

/// Result returned by Scryer's `addTitleAndQueueDownload` mutation.
@immutable
final class ScryerAddTitleResult {
  const ScryerAddTitleResult({
    required this.titleId,
    required this.name,
    required this.queued,
  });

  final String titleId;
  final String name;
  final bool queued;
}

/// Client for Scryer's `/health` endpoint and Bearer-authenticated GraphQL API.
class ScryerClient {
  ScryerClient({
    required String baseUrl,
    required this._apiKey,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 30),
  }) : _client = ServiceHttpClient(
         baseUrl: baseUrl,
         serviceName: 'Scryer',
         httpClient: httpClient,
         redactor: redactor,
         timeout: timeout,
       ) {
    _client.redactor.register(_apiKey);
  }

  static const String _titlesQuery = '''
      query Titles(\$facet: MediaFacetValue, \$limit: Int, \$offset: Int) {
        titles(facet: \$facet, limit: \$limit, offset: \$offset) {
          hasMore
          totalCount
          items {
            id
            name
            facet
            monitored
            year
            imdbId
            sizeBytes
            episodesOnDisk
            episodesOwned
            episodesTotal
            externalIds {
              source
              value
            }
          }
        }
      }
''';

  static const String _addTitleAndQueueMutation = '''
      mutation AddTitleAndQueueDownload(\$input: AddTitleInput!) {
        addTitleAndQueueDownload(input: \$input) {
          title {
            id
            name
          }
          downloadJobId
        }
      }
''';

  final String _apiKey;
  final ServiceHttpClient _client;

  Map<String, String> get _headers => <String, String>{
    'Authorization': 'Bearer $_apiKey',
  };

  /// Checks `GET /health` on the Scryer server.
  Future<bool> getHealth() async {
    final response = await _client.send(
      http.Request('GET', _client.buildUri('/health'))
        ..headers.addAll(_headers),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _client.mapHttpError(response.statusCode, response.body);
    }
    return true;
  }

  /// Queries a single page of Scryer library titles.
  Future<ScryerTitlePage> getTitlesPage({
    String? facet,
    int limit = 200,
    int offset = 0,
  }) async {
    final normalizedFacet = facet?.trim().toUpperCase();
    final data = await _postGraphQl(_titlesQuery, <String, Object?>{
      if (normalizedFacet != null && normalizedFacet.isNotEmpty)
        'facet': normalizedFacet,
      'limit': limit,
      'offset': offset,
    });
    final rawPayload = data['titles'];
    if (rawPayload is List) {
      final items = <ScryerTitle>[
        for (final entry in rawPayload)
          if (entry is Map)
            ScryerTitle.fromJson(Map<String, Object?>.from(entry)),
      ];
      return ScryerTitlePage(
        items: items,
        hasMore: false,
        totalCount: items.length,
      );
    }
    if (rawPayload is! Map) {
      return ScryerTitlePage(
        items: const <ScryerTitle>[],
        hasMore: false,
        totalCount: 0,
      );
    }
    final rawItems = rawPayload['items'];
    final items = rawItems is List
        ? <ScryerTitle>[
            for (final entry in rawItems)
              if (entry is Map)
                ScryerTitle.fromJson(Map<String, Object?>.from(entry)),
          ]
        : const <ScryerTitle>[];
    final hasMore = rawPayload['hasMore'] == true;
    final rawTotal = rawPayload['totalCount'];
    final totalCount = rawTotal is num ? rawTotal.toInt() : items.length;
    return ScryerTitlePage(
      items: items,
      hasMore: hasMore,
      totalCount: totalCount,
    );
  }

  /// Queries existing library titles across pages (up to 200 pages).
  Future<List<ScryerTitle>> getTitles({String? facet}) async {
    const pageSize = 200;
    const maxPages = 200;
    final all = <ScryerTitle>[];
    for (var page = 0; page < maxPages; page += 1) {
      final result = await getTitlesPage(
        facet: facet,
        limit: pageSize,
        offset: page * pageSize,
      );
      all.addAll(result.items);
      if (result.items.isEmpty || !result.hasMore) {
        break;
      }
    }
    return all;
  }

  /// Calls Scryer's `addTitleAndQueueDownload` GraphQL mutation.
  Future<ScryerAddTitleResult> addTitleAndQueueDownload({
    required String name,
    required String facet,
    String? tvdbId,
    String? tmdbId,
    String? imdbId,
    String? anilistId,
    String? rootFolderPath,
    bool monitored = true,
    List<String> tags = const <String>[],
  }) async {
    final data = await _postGraphQl(
      _addTitleAndQueueMutation,
      <String, Object?>{
        'input': _buildAddTitleInput(
          name: name,
          facet: facet,
          tvdbId: tvdbId,
          tmdbId: tmdbId,
          imdbId: imdbId,
          anilistId: anilistId,
          rootFolderPath: rootFolderPath,
          monitored: monitored,
          tags: tags,
        ),
      },
    );
    final payload = data['addTitleAndQueueDownload'];
    final title = payload is Map ? payload['title'] : null;
    if (title is! Map) {
      throw const UpstreamError(
        'Scryer addTitleAndQueueDownload response is missing title.',
      );
    }
    return ScryerAddTitleResult(
      titleId: '${title['id'] ?? ''}',
      name: (title['name'] as String?) ?? name,
      queued: true,
    );
  }

  void close() => _client.close();

  static Map<String, Object?> _buildAddTitleInput({
    required String name,
    required String facet,
    String? tvdbId,
    String? tmdbId,
    String? imdbId,
    String? anilistId,
    String? rootFolderPath,
    required bool monitored,
    required List<String> tags,
  }) {
    final parsedTmdbId = tmdbId != null && tmdbId.trim().isNotEmpty
        ? int.tryParse(tmdbId.trim())
        : null;
    final externalIds = <Map<String, Object?>>[
      if (anilistId != null && anilistId.trim().isNotEmpty)
        <String, Object?>{'source': 'anilist', 'value': anilistId.trim()},
      if (tmdbId != null && tmdbId.trim().isNotEmpty && parsedTmdbId == null)
        <String, Object?>{'source': 'tmdb', 'value': tmdbId.trim()},
    ];
    return <String, Object?>{
      'name': name,
      'facet': facet.trim().toUpperCase(),
      if (tvdbId != null && tvdbId.trim().isNotEmpty) 'tvdbId': tvdbId.trim(),
      'tmdbId': ?parsedTmdbId,
      if (imdbId != null && imdbId.trim().isNotEmpty) 'imdbId': imdbId.trim(),
      if (externalIds.isNotEmpty) 'externalIds': externalIds,
      'monitored': monitored,
      'tags': tags,
    };
  }

  Future<Map<String, Object?>> _postGraphQl(
    String query,
    Map<String, Object?> variables,
  ) async {
    final decoded = await _client.sendJson(
      'POST',
      '/graphql',
      headers: _headers,
      body: <String, Object?>{'query': query, 'variables': variables},
    );
    if (decoded is! Map) {
      throw const UpstreamError('Expected JSON object from Scryer.');
    }
    final errors = decoded['errors'];
    if (errors is List && errors.isNotEmpty) {
      final first = errors.first;
      final message = first is Map && first['message'] is String
          ? first['message'] as String
          : 'GraphQL error';
      throw UpstreamError(_client.redactor.redactString(message));
    }
    final data = decoded['data'];
    if (data is! Map) {
      throw const UpstreamError('Missing GraphQL data from Scryer.');
    }
    return Map<String, Object?>.from(data);
  }
}
