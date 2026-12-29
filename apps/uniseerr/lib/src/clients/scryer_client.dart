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

/// Root folder record returned by Scryer GraphQL `rootFolders`.
@immutable
final class ScryerRootFolder {
  const ScryerRootFolder({required this.path, required this.isDefault});

  factory ScryerRootFolder.fromJson(Map<String, Object?> json) {
    return ScryerRootFolder(
      path: (json['path'] as String?) ?? '',
      isDefault: json['isDefault'] == true,
    );
  }

  final String path;
  final bool isDefault;

  Map<String, Object?> toJson() => <String, Object?>{
    'path': path,
    'isDefault': isDefault,
  };
}

/// Quality profile option returned by Scryer GraphQL
/// `titleCatalogQualityProfileOptions`.
@immutable
final class ScryerQualityProfile {
  const ScryerQualityProfile({required this.id, required this.name});

  factory ScryerQualityProfile.fromJson(Map<String, Object?> json) {
    return ScryerQualityProfile(
      id: (json['id'] as String?) ?? '',
      name: (json['name'] as String?) ?? '',
    );
  }

  final String id;
  final String name;

  Map<String, Object?> toJson() => <String, Object?>{'id': id, 'name': name};
}

/// Tag definition returned by Scryer GraphQL `titleTagDefinitions`.
@immutable
final class ScryerTagDefinition {
  const ScryerTagDefinition({required this.id, required this.label});

  factory ScryerTagDefinition.fromJson(Map<String, Object?> json) {
    return ScryerTagDefinition(
      id: (json['id'] as String?) ?? '',
      label: (json['label'] as String?) ?? '',
    );
  }

  final String id;
  final String label;

  Map<String, Object?> toJson() => <String, Object?>{'id': id, 'label': label};
}

/// Library record returned by Scryer GraphQL `libraries`.
@immutable
final class ScryerLibrary {
  const ScryerLibrary({
    required this.id,
    required this.name,
    required this.facet,
    required this.isDefault,
    this.qualityProfileId,
    this.defaultMonitorType,
  });

  factory ScryerLibrary.fromJson(Map<String, Object?> json) {
    return ScryerLibrary(
      id: (json['id'] as String?) ?? '',
      name: (json['name'] as String?) ?? '',
      facet: (json['facet'] as String?) ?? '',
      isDefault: json['isDefault'] == true,
      qualityProfileId: json['qualityProfileId'] as String?,
      defaultMonitorType: json['defaultMonitorType'] as String?,
    );
  }

  final String id;
  final String name;
  final String facet;
  final bool isDefault;
  final String? qualityProfileId;
  final String? defaultMonitorType;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'name': name,
    'facet': facet,
    'isDefault': isDefault,
    if (qualityProfileId != null) 'qualityProfileId': qualityProfileId,
    if (defaultMonitorType != null) 'defaultMonitorType': defaultMonitorType,
  };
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

  static const String _rootFoldersQuery = '''
      query RootFolders(\$facet: MediaFacetValue!) {
        rootFolders(facet: \$facet) {
          path
          isDefault
        }
      }
''';

  static const String _qualityProfilesQuery = '''
      query QualityProfiles(\$facet: MediaFacetValue) {
        titleCatalogQualityProfileOptions(facet: \$facet) {
          id
          name
        }
      }
''';

  static const String _tagDefinitionsQuery = '''
      query TitleTagDefinitions {
        titleTagDefinitions {
          id
          label
        }
      }
''';

  static const String _librariesQuery = '''
      query Libraries(\$facet: MediaFacetValue) {
        libraries(facet: \$facet) {
          id
          name
          facet
          isDefault
          qualityProfileId
          defaultMonitorType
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

  static const String _updateTitleMutation = '''
      mutation UpdateTitle(\$input: UpdateTitleInput!) {
        updateTitle(input: \$input) {
          id
          name
          monitored
        }
      }
''';

  static const String _updateTitleTagsMutation = '''
      mutation UpdateTitleTags(\$input: UpdateTitleTagsInput!) {
        updateTitleTags(input: \$input) {
          id
          tags
        }
      }
''';

  static const String _triggerAcquisitionSearchMutation = '''
      mutation TriggerAcquisitionSearch(\$input: TriggerAcquisitionSearchInput!) {
        triggerAcquisitionSearch(input: \$input) {
          id
          state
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

  /// Queries configured root folders for [facet].
  Future<List<ScryerRootFolder>> getRootFolders(String facet) async {
    final data = await _postGraphQl(_rootFoldersQuery, <String, Object?>{
      'facet': facet.trim().toUpperCase(),
    });
    final raw = data['rootFolders'];
    if (raw is! List) {
      return const <ScryerRootFolder>[];
    }
    return <ScryerRootFolder>[
      for (final entry in raw)
        if (entry is Map)
          ScryerRootFolder.fromJson(Map<String, Object?>.from(entry)),
    ];
  }

  /// Queries available quality profiles (optionally filtered by [facet]).
  Future<List<ScryerQualityProfile>> getQualityProfiles({String? facet}) async {
    final normalizedFacet = facet?.trim().toUpperCase();
    final data = await _postGraphQl(_qualityProfilesQuery, <String, Object?>{
      if (normalizedFacet != null && normalizedFacet.isNotEmpty)
        'facet': normalizedFacet,
    });
    final raw = data['titleCatalogQualityProfileOptions'];
    if (raw is! List) {
      return const <ScryerQualityProfile>[];
    }
    return <ScryerQualityProfile>[
      for (final entry in raw)
        if (entry is Map)
          ScryerQualityProfile.fromJson(Map<String, Object?>.from(entry)),
    ];
  }

  /// Queries configured tag definitions from Scryer.
  Future<List<ScryerTagDefinition>> getTagDefinitions() async {
    final data = await _postGraphQl(
      _tagDefinitionsQuery,
      const <String, Object?>{},
    );
    final raw = data['titleTagDefinitions'];
    if (raw is! List) {
      return const <ScryerTagDefinition>[];
    }
    return <ScryerTagDefinition>[
      for (final entry in raw)
        if (entry is Map)
          ScryerTagDefinition.fromJson(Map<String, Object?>.from(entry)),
    ];
  }

  /// Queries configured libraries (optionally filtered by [facet]).
  Future<List<ScryerLibrary>> getLibraries({String? facet}) async {
    final normalizedFacet = facet?.trim().toUpperCase();
    final data = await _postGraphQl(_librariesQuery, <String, Object?>{
      if (normalizedFacet != null && normalizedFacet.isNotEmpty)
        'facet': normalizedFacet,
    });
    final raw = data['libraries'];
    if (raw is! List) {
      return const <ScryerLibrary>[];
    }
    return <ScryerLibrary>[
      for (final entry in raw)
        if (entry is Map)
          ScryerLibrary.fromJson(Map<String, Object?>.from(entry)),
    ];
  }

  /// Scans Scryer titles for [facet] and returns the first match across the
  /// provided external IDs.
  Future<ScryerTitle?> findTitleByExternalIds({
    String? anilistId,
    String? tmdbId,
    String? tvdbId,
    String? imdbId,
    String? facet,
  }) async {
    String? normalize(String? raw, {bool lower = false}) {
      final trimmed = raw?.trim();
      if (trimmed == null || trimmed.isEmpty) {
        return null;
      }
      return lower ? trimmed.toLowerCase() : trimmed;
    }

    final targetAnilist = normalize(anilistId);
    final targetTmdb = normalize(tmdbId);
    final targetTvdb = normalize(tvdbId);
    final targetImdb = normalize(imdbId, lower: true);
    if (targetAnilist == null &&
        targetTmdb == null &&
        targetTvdb == null &&
        targetImdb == null) {
      return null;
    }

    bool matchesSource(
      ScryerTitle title,
      String source,
      String? convenienceValue,
      String target, {
      bool lower = false,
    }) {
      final normalizedConvenience = normalize(convenienceValue, lower: lower);
      if (normalizedConvenience == target) {
        return true;
      }
      final list = title.externalIdsBySource[source];
      if (list == null) {
        return false;
      }
      return list.any((entry) => normalize(entry, lower: lower) == target);
    }

    final titles = await getTitles(facet: facet);
    for (final title in titles) {
      if (targetAnilist != null &&
          matchesSource(title, 'anilist', title.anilistId, targetAnilist)) {
        return title;
      }
      if (targetTvdb != null &&
          matchesSource(title, 'tvdb', title.tvdbId, targetTvdb)) {
        return title;
      }
      if (targetTmdb != null &&
          matchesSource(title, 'tmdb', title.tmdbId, targetTmdb)) {
        return title;
      }
      if (targetImdb != null &&
          matchesSource(title, 'imdb', title.imdbId, targetImdb, lower: true)) {
        return title;
      }
    }
    return null;
  }

  /// Updates an existing Scryer title's monitoring options via `updateTitle`.
  Future<ScryerTitle> updateTitleOptions({
    required String titleId,
    String? qualityProfileId,
    String? monitorType,
    List<int>? seasonNumbers,
  }) async {
    final trimmedQualityProfileId = qualityProfileId?.trim();
    final trimmedMonitorType = monitorType?.trim();
    final options = <String, Object?>{
      if (trimmedQualityProfileId != null && trimmedQualityProfileId.isNotEmpty)
        'qualityProfileId': trimmedQualityProfileId,
      if (trimmedMonitorType != null && trimmedMonitorType.isNotEmpty)
        'monitorType': trimmedMonitorType,
      if (seasonNumbers != null && seasonNumbers.isNotEmpty)
        'monitorSelection': <String, Object?>{'seasonNumbers': seasonNumbers},
    };
    final data = await _postGraphQl(_updateTitleMutation, <String, Object?>{
      'input': <String, Object?>{'titleId': titleId, 'options': options},
    });
    final payload = data['updateTitle'];
    if (payload is! Map) {
      throw const UpstreamError('Scryer updateTitle response is missing data.');
    }
    return ScryerTitle.fromJson(Map<String, Object?>.from(payload));
  }

  /// Adds [tags] to an existing Scryer title via a single `updateTitleTags`
  /// mutation, skipping blank or duplicate entries.
  Future<void> addTagsToTitle({
    required String titleId,
    required List<String> tags,
  }) async {
    final trimmedTitleId = titleId.trim();
    if (trimmedTitleId.isEmpty) {
      throw const ValidationError('Scryer addTagsToTitle requires titleId.');
    }
    final uniqueTags = <String>[];
    final seenLower = <String>{};
    for (final raw in tags) {
      final trimmed = raw.trim();
      if (trimmed.isNotEmpty && seenLower.add(trimmed.toLowerCase())) {
        uniqueTags.add(trimmed);
      }
    }
    if (uniqueTags.isEmpty) {
      return;
    }
    await _postGraphQl(_updateTitleTagsMutation, <String, Object?>{
      'input': <String, Object?>{
        'titleIds': <String>[trimmedTitleId],
        'add': uniqueTags,
      },
    });
  }

  /// Adds [tag] to an existing Scryer title via `updateTitleTags`.
  Future<void> addTagToTitle({
    required String titleId,
    required String tag,
  }) async {
    final trimmedTitleId = titleId.trim();
    final trimmedTag = tag.trim();
    if (trimmedTitleId.isEmpty) {
      throw const ValidationError('Scryer addTagToTitle requires titleId.');
    }
    if (trimmedTag.isEmpty) {
      throw const ValidationError('Scryer addTagToTitle requires tag.');
    }
    await addTagsToTitle(titleId: trimmedTitleId, tags: <String>[trimmedTag]);
  }

  /// Triggers an automatic missing-episode acquisition search on Scryer.
  Future<Map<String, Object?>> triggerAcquisitionSearch({
    required String titleId,
    int? seasonNumber,
  }) async {
    final data = await _postGraphQl(
      _triggerAcquisitionSearchMutation,
      <String, Object?>{
        'input': <String, Object?>{
          'intent': 'AUTOMATIC',
          'wantedKind': 'MISSING',
          'titleId': titleId,
          'seasonNumber': ?seasonNumber,
        },
      },
    );
    final payload = data['triggerAcquisitionSearch'];
    if (payload is! Map) {
      throw const UpstreamError(
        'Scryer triggerAcquisitionSearch response is missing data.',
      );
    }
    return Map<String, Object?>.from(payload);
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
    String? libraryId,
    String? qualityProfileId,
    String? monitorType,
    List<int>? seasonNumbers,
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
          libraryId: libraryId,
          qualityProfileId: qualityProfileId,
          monitorType: monitorType,
          seasonNumbers: seasonNumbers,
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
    String? libraryId,
    String? qualityProfileId,
    String? monitorType,
    List<int>? seasonNumbers,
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
    final trimmedLibraryId = libraryId?.trim();
    final trimmedQualityProfileId = qualityProfileId?.trim();
    final trimmedMonitorType = monitorType?.trim();
    final hasSeasons = seasonNumbers != null && seasonNumbers.isNotEmpty;
    final options = <String, Object?>{
      if (trimmedQualityProfileId != null && trimmedQualityProfileId.isNotEmpty)
        'qualityProfileId': trimmedQualityProfileId,
      if (trimmedMonitorType != null && trimmedMonitorType.isNotEmpty)
        'monitorType': trimmedMonitorType,
      if (hasSeasons)
        'monitorSelection': <String, Object?>{'seasonNumbers': seasonNumbers},
    };
    return <String, Object?>{
      'name': name,
      'facet': facet.trim().toUpperCase(),
      if (tvdbId != null && tvdbId.trim().isNotEmpty) 'tvdbId': tvdbId.trim(),
      'tmdbId': ?parsedTmdbId,
      if (imdbId != null && imdbId.trim().isNotEmpty) 'imdbId': imdbId.trim(),
      if (externalIds.isNotEmpty) 'externalIds': externalIds,
      if (trimmedLibraryId != null && trimmedLibraryId.isNotEmpty)
        'libraryId': trimmedLibraryId,
      if (options.isNotEmpty) 'options': options,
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
