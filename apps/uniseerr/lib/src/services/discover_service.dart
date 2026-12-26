import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/anilist_client.dart';
import '../clients/tmdb_client.dart';
import '../config/uniseerr_config.dart';
import '../domain/media_identity.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'cover_store.dart';
import 'integration_service.dart';
import 'portal_serializers.dart';

/// Unified multi-domain discovery, omnisearch, provider browse, item detail,
/// and interactive release search backed by SFW/adult-partitioned [TtlCache].
class DiscoverService {
  DiscoverService({
    required this.database,
    required this.config,
    required this.integrationService,
    required this.coverStore,
    this.tmdbClient,
    this.anilistClient,
    TtlCache<String, Object?>? cache,
  }) : cache =
           cache ??
           TtlCache<String, Object?>(
             maxEntries: 500,
             defaultTtl: const Duration(minutes: 5),
           );

  final UniseerrDatabase database;
  final UniseerrConfig config;
  final IntegrationService integrationService;
  final CoverStore coverStore;
  final TmdbClient? tmdbClient;
  final AniListClient? anilistClient;
  final TtlCache<String, Object?> cache;

  /// Clears all cached discovery responses (called when adult policy changes).
  void invalidateCache() => cache.clear();

  /// Returns unified discovery rails partitioned strictly by
  /// [AdultPolicy.cacheScope].
  Future<Map<String, Object?>> discover({
    required String filter,
    required bool serverAllowAdult,
    required bool userAllowAdult,
    int page = 1,
  }) async {
    final effectiveAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    );
    final scope = AdultPolicy.cacheScope(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    );
    final normalizedFilter = filter.trim().toLowerCase().isEmpty
        ? 'all'
        : filter.trim().toLowerCase();
    final cacheKey = '$scope:discover:$normalizedFilter:$page';
    final cached = cache.get(cacheKey);
    List<Map<String, Object?>> rails;
    if (cached is List<Map<String, Object?>>) {
      rails = cached;
    } else {
      rails = await _fetchDiscoverRails(
        normalizedFilter: normalizedFilter,
        allowAdult: effectiveAdult,
        page: page,
      );
      cache.set(cacheKey, rails);
    }

    final enabledDomains = PortalSerializers.readEnabledDomains(database)
        .toSet();
    final overlaidRails = <Map<String, Object?>>[];
    final flatItems = <Map<String, Object?>>[];
    for (final rail in rails) {
      final rawItems = rail['items'] as List<CatalogItem>;
      final visible = <Map<String, Object?>>[];
      for (final item in rawItems) {
        if (!enabledDomains.contains(item.id.mediaType)) {
          continue;
        }
        final itemIsAdult = _isItemAdult(item);
        if (!AdultPolicy.canView(
          isAdult: itemIsAdult,
          serverAllowAdult: serverAllowAdult,
          userAllowAdult: userAllowAdult,
        )) {
          continue;
        }
        final serialized = _serializeCatalogItem(
          item,
          effectiveAdult: effectiveAdult,
          isAdultOverride: itemIsAdult,
        );
        visible.add(serialized);
        flatItems.add(serialized);
      }
      if (visible.isNotEmpty) {
        overlaidRails.add(<String, Object?>{
          'id': rail['id'],
          'title': rail['title'],
          if (rail['mediaType'] != null) 'mediaType': rail['mediaType'],
          'items': visible,
        });
      }
    }

    return <String, Object?>{'rails': overlaidRails, 'items': flatItems};
  }

  /// Performs unified omnisearch across configured metadata providers and
  /// Fulfillment instances using adult-partitioned caching.
  Future<Map<String, Object?>> search({
    required String query,
    String? mediaTypeFilter,
    String? providerId,
    required bool serverAllowAdult,
    required bool userAllowAdult,
    int page = 1,
  }) async {
    final trimmedQuery = query.trim();
    if (trimmedQuery.isEmpty) {
      return const <String, Object?>{
        'items': <Map<String, Object?>>[],
        'total': 0,
      };
    }
    final effectiveAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    );
    final scope = AdultPolicy.cacheScope(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    );
    final normalizedType = mediaTypeFilter?.trim().toLowerCase() ?? 'all';
    final normalizedProvider = providerId?.trim().toLowerCase();
    final providerSegment =
        normalizedProvider != null && normalizedProvider.isNotEmpty
        ? normalizedProvider
        : 'any';
    final cacheKey =
        '$scope:search:$normalizedType:$providerSegment:$page:$trimmedQuery';
    final cached = cache.get(cacheKey);
    List<CatalogItem> items;
    if (cached is List<CatalogItem>) {
      items = cached;
    } else {
      items = await _fetchSearchItems(
        query: trimmedQuery,
        normalizedType: normalizedType,
        providerId: normalizedProvider,
        allowAdult: effectiveAdult,
        page: page,
      );
      cache.set(cacheKey, items);
    }

    final enabledDomains = PortalSerializers.readEnabledDomains(database)
        .toSet();
    final visible = <Map<String, Object?>>[];
    for (final item in items) {
      if (!enabledDomains.contains(item.id.mediaType)) {
        continue;
      }
      if (normalizedProvider != null &&
          normalizedProvider.isNotEmpty &&
          item.id.providerId.toLowerCase() != normalizedProvider) {
        continue;
      }
      final itemIsAdult = _isItemAdult(item);
      if (!AdultPolicy.canView(
        isAdult: itemIsAdult,
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: userAllowAdult,
      )) {
        continue;
      }
      visible.add(
        _serializeCatalogItem(
          item,
          effectiveAdult: effectiveAdult,
          isAdultOverride: itemIsAdult,
        ),
      );
    }
    return <String, Object?>{'items': visible, 'total': visible.length};
  }

  /// Browses items from a specific provider or media type.
  Future<Map<String, Object?>> browseCatalog({
    String? mediaTypeFilter,
    String? providerId,
    String? query,
    int page = 1,
    int limit = 24,
    required bool serverAllowAdult,
    required bool userAllowAdult,
  }) async {
    final effectiveAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    );
    final scope = AdultPolicy.cacheScope(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    );
    final cacheKey =
        '$scope:browse:${mediaTypeFilter ?? 'all'}:${providerId ?? 'any'}:${query ?? ''}:$page:$limit';
    final cached = cache.get(cacheKey);
    List<CatalogItem> items;
    if (cached is List<CatalogItem>) {
      items = cached;
    } else {
      items = await _fetchBrowseItems(
        mediaType: MediaType.tryParse(mediaTypeFilter),
        providerId: providerId?.trim().toLowerCase(),
        query: query?.trim(),
        page: page,
        limit: limit,
        allowAdult: effectiveAdult,
      );
      cache.set(cacheKey, items);
    }
    final enabledDomains = PortalSerializers.readEnabledDomains(database)
        .toSet();
    final visible = <Map<String, Object?>>[];
    for (final item in items) {
      if (!enabledDomains.contains(item.id.mediaType)) {
        continue;
      }
      final itemIsAdult = _isItemAdult(item);
      if (!AdultPolicy.canView(
        isAdult: itemIsAdult,
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: userAllowAdult,
      )) {
        continue;
      }
      visible.add(
        _serializeCatalogItem(
          item,
          effectiveAdult: effectiveAdult,
          isAdultOverride: itemIsAdult,
        ),
      );
    }
    return <String, Object?>{'items': visible};
  }

  /// Fetches full item detail while enforcing [AdultPolicy].
  Future<Map<String, Object?>> getItemDetail({
    required CanonicalMediaId mediaId,
    required bool serverAllowAdult,
    required bool userAllowAdult,
  }) async {
    final effectiveAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    );
    if (!AdultPolicy.canView(
      isAdult: _isLocallyAdult(mediaId),
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    )) {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }
    CatalogDetail? detail;

    if (mediaId.providerId == 'tmdb' && tmdbClient != null) {
      final numericId = int.tryParse(mediaId.externalId);
      if (numericId == null) {
        throw const ValidationError('TMDB externalId must be numeric.');
      }
      detail = mediaId.mediaType == MediaType.tv
          ? await tmdbClient!.getTvDetail(numericId, allowAdult: effectiveAdult)
          : await tmdbClient!.getMovieDetail(
              numericId,
              allowAdult: effectiveAdult,
            );
    } else if (mediaId.providerId == 'anilist' &&
        anilistClient != null &&
        config.anilistEnabled) {
      final numericId = int.tryParse(mediaId.externalId);
      if (numericId == null) {
        throw const ValidationError('AniList externalId must be numeric.');
      }
      detail = await anilistClient!.getMediaDetail(
        mediaType: mediaId.mediaType,
        anilistId: numericId,
        allowAdult: effectiveAdult,
      );
    } else {
      detail = await _fetchFulfillmentDetail(
        mediaId: mediaId,
        allowAdult: effectiveAdult,
      );
    }

    if (detail == null) {
      throw NotFoundError('Catalog item "${mediaId.key}" was not found.');
    }
    final effectiveItemIsAdult = detail.isAdult || _isLocallyAdult(mediaId);
    if (!AdultPolicy.canView(
      isAdult: effectiveItemIsAdult,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    )) {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }

    final baseItem = _serializeCatalogItem(
      detail.toSummary(),
      effectiveAdult: effectiveAdult,
      isAdultOverride: effectiveItemIsAdult,
    );
    if (mediaId.mediaType == MediaType.manga ||
        mediaId.mediaType == MediaType.audio) {
      final store = (await ProviderExtension.stores())[mediaId.providerId];
      if (store?['fulfillmentUnavailable'] case final String reason) {
        baseItem['fulfillmentUnavailable'] = reason;
      }
    }
    return <String, Object?>{
      ...baseItem,
      if (detail.creators.isNotEmpty) 'creator': detail.creators.join(', '),
      if (detail.tags.isNotEmpty) 'genres': detail.tags,
      if (detail.runtimeMinutes != null)
        'durationMinutes': detail.runtimeMinutes,
      if (detail.unitCount != null) 'pageCount': detail.unitCount,
    };
  }

  /// Searches candidate releases across enabled `inkarr`/`phonarr` instances.
  Future<List<Map<String, Object?>>> searchReleases({
    required String query,
    MediaType? mediaType,
    String? providerId,
    String? externalId,
    required bool serverAllowAdult,
    required bool userAllowAdult,
  }) async {
    final enabledDomains = PortalSerializers.readEnabledDomains(database)
        .toSet();
    if (mediaType != null && !enabledDomains.contains(mediaType)) {
      return const <Map<String, Object?>>[];
    }
    final targetKinds = <ServiceInstanceKind>[
      if ((mediaType == null || mediaType == MediaType.manga) &&
          enabledDomains.contains(MediaType.manga))
        ServiceInstanceKind.inkarr,
      if ((mediaType == null || mediaType == MediaType.audio) &&
          enabledDomains.contains(MediaType.audio))
        ServiceInstanceKind.phonarr,
    ];
    if (targetKinds.isEmpty) {
      return const <Map<String, Object?>>[];
    }
    final cleanProviderId = providerId?.trim().toLowerCase();
    final cleanExternalId = externalId?.trim();
    if (cleanProviderId != null &&
        cleanProviderId.isNotEmpty &&
        cleanExternalId != null &&
        cleanExternalId.isNotEmpty) {
      final candidateMediaTypes = mediaType != null
          ? <MediaType>[mediaType]
          : <MediaType>[
              if (targetKinds.contains(ServiceInstanceKind.inkarr))
                MediaType.manga,
              if (targetKinds.contains(ServiceInstanceKind.phonarr))
                MediaType.audio,
            ];
      final isKnownAdult = candidateMediaTypes.any(
        (candidateType) => _isLocallyAdult(
          CanonicalMediaId(
            mediaType: candidateType,
            providerId: cleanProviderId,
            externalId: cleanExternalId,
          ),
        ),
      );
      if (isKnownAdult &&
          !AdultPolicy.canView(
            isAdult: true,
            serverAllowAdult: serverAllowAdult,
            userAllowAdult: userAllowAdult,
          )) {
        throw const ForbiddenError(
          'Adult content is disabled for this account.',
          code: 'adult_policy_denied',
        );
      }
    }
    final eligibleInstances = <ServiceInstanceRecord>[
      for (final kind in targetKinds)
        for (final instance in database.listInstances(
          kind: kind,
          enabled: true,
        ))
          if (AdultPolicy.canView(
            isAdult: instance.isAdult,
            serverAllowAdult: serverAllowAdult,
            userAllowAdult: userAllowAdult,
          ))
            instance,
    ];
    final batches = await Future.wait(
      eligibleInstances.map((instance) async {
        final client = integrationService.createFulfillmentClient(instance);
        try {
          final candidates = await client.searchReleases(
            query: query,
            providerId: providerId,
            externalId: externalId,
          );
          return <Map<String, Object?>>[
            for (final candidate in candidates)
              <String, Object?>{
                'id': '${instance.id}:${candidate.indexerId}:${candidate.guid}',
                'guid': candidate.guid,
                'indexerId': candidate.indexerId,
                if (candidate.indexerName != null)
                  'indexer': candidate.indexerName,
                'title': candidate.title,
                'sizeLabel': _formatBytes(candidate.sizeBytes),
                'sizeBytes': candidate.sizeBytes,
                'format': candidate.protocol,
                'instanceId': instance.id,
                'instanceName': instance.name,
                if (candidate.seeders != null) 'seeders': candidate.seeders,
              },
          ];
        } on Object {
          // One unreachable fulfillment instance must not fail sibling results.
          return const <Map<String, Object?>>[];
        } finally {
          client.close();
        }
      }),
    );
    return <Map<String, Object?>>[for (final batch in batches) ...batch];
  }

  Future<List<Map<String, Object?>>> _fetchDiscoverRails({
    required String normalizedFilter,
    required bool allowAdult,
    required int page,
  }) async {
    final includeAll = normalizedFilter == 'all';
    final selectedType = includeAll
        ? null
        : MediaType.tryParse(normalizedFilter);
    final tasks = <Future<Map<String, Object?>?>>[];

    if (tmdbClient != null) {
      if (includeAll || selectedType == MediaType.movie) {
        tasks.add(() async {
          try {
            final movies = await tmdbClient!.discoverMovies(
              page: page,
              allowAdult: allowAdult,
            );
            return <String, Object?>{
              'id': 'tmdb-movies',
              'title': 'Trending Movies',
              'mediaType': MediaType.movie.wireValue,
              'items': movies,
            };
          } on Object {
            return null;
          }
        }());
      }
      if (includeAll || selectedType == MediaType.tv) {
        tasks.add(() async {
          try {
            final shows = await tmdbClient!.discoverTv(
              page: page,
              allowAdult: allowAdult,
            );
            return <String, Object?>{
              'id': 'tmdb-tv',
              'title': 'Trending TV Shows',
              'mediaType': MediaType.tv.wireValue,
              'items': shows,
            };
          } on Object {
            return null;
          }
        }());
      }
    }

    if (anilistClient != null && config.anilistEnabled) {
      if (includeAll || selectedType == MediaType.anime) {
        tasks.add(() async {
          try {
            final anime = await anilistClient!.discover(
              mediaType: MediaType.anime,
              page: page,
              allowAdult: allowAdult,
            );
            return <String, Object?>{
              'id': 'anilist-anime',
              'title': 'Popular Anime',
              'mediaType': MediaType.anime.wireValue,
              'items': anime,
            };
          } on Object {
            return null;
          }
        }());
      }
      if (includeAll || selectedType == MediaType.manga) {
        tasks.add(() async {
          try {
            final manga = await anilistClient!.discover(
              mediaType: MediaType.manga,
              page: page,
              allowAdult: allowAdult,
            );
            return <String, Object?>{
              'id': 'anilist-manga',
              'title': 'Popular Manga',
              'mediaType': MediaType.manga.wireValue,
              'items': manga,
            };
          } on Object {
            return null;
          }
        }());
      }
    }

    if (includeAll || selectedType == MediaType.manga) {
      tasks.add(() async {
        final inkarrItems = await _browseFulfillmentKind(
          ServiceInstanceKind.inkarr,
          MediaType.manga,
          page: page,
          allowAdult: allowAdult,
        );
        if (inkarrItems.isEmpty) {
          return null;
        }
        return <String, Object?>{
          'id': 'inkarr-manga',
          'title': 'Inkarr Comics & Manga',
          'mediaType': MediaType.manga.wireValue,
          'items': inkarrItems,
        };
      }());
    }

    if (includeAll || selectedType == MediaType.audio) {
      tasks.add(() async {
        final phonarrItems = await _browseFulfillmentKind(
          ServiceInstanceKind.phonarr,
          MediaType.audio,
          page: page,
          allowAdult: allowAdult,
        );
        if (phonarrItems.isEmpty) {
          return null;
        }
        return <String, Object?>{
          'id': 'phonarr-audio',
          'title': 'Phonarr Audio & Voiceworks',
          'mediaType': MediaType.audio.wireValue,
          'items': phonarrItems,
        };
      }());
    }

    final resolved = await Future.wait(tasks);
    return <Map<String, Object?>>[for (final rail in resolved) ?rail];
  }

  Future<List<CatalogItem>> _fetchSearchItems({
    required String query,
    required String normalizedType,
    String? providerId,
    required bool allowAdult,
    required int page,
  }) async {
    final includeAll = normalizedType == 'all';
    final selectedType = includeAll ? null : MediaType.tryParse(normalizedType);
    final filterByProvider = providerId != null && providerId.isNotEmpty;
    final allowTmdb = !filterByProvider || providerId == 'tmdb';
    final allowAnilist = !filterByProvider || providerId == 'anilist';
    final allowFulfillment =
        !filterByProvider || (providerId != 'tmdb' && providerId != 'anilist');

    final tasks = <Future<List<CatalogItem>>>[];

    if (allowTmdb &&
        tmdbClient != null &&
        (includeAll ||
            selectedType == MediaType.movie ||
            selectedType == MediaType.tv)) {
      tasks.add(() async {
        try {
          final tmdbResults = await tmdbClient!.searchMulti(
            query: query,
            page: page,
            allowAdult: allowAdult,
          );
          return <CatalogItem>[
            for (final item in tmdbResults)
              if (selectedType == null || item.id.mediaType == selectedType)
                item,
          ];
        } on Object {
          return const <CatalogItem>[];
        }
      }());
    }

    if (allowAnilist && anilistClient != null && config.anilistEnabled) {
      if (includeAll || selectedType == MediaType.anime) {
        tasks.add(() async {
          try {
            return await anilistClient!.search(
              mediaType: MediaType.anime,
              query: query,
              page: page,
              allowAdult: allowAdult,
            );
          } on Object {
            return const <CatalogItem>[];
          }
        }());
      }
      if (includeAll || selectedType == MediaType.manga) {
        tasks.add(() async {
          try {
            return await anilistClient!.search(
              mediaType: MediaType.manga,
              query: query,
              page: page,
              allowAdult: allowAdult,
            );
          } on Object {
            return const <CatalogItem>[];
          }
        }());
      }
    }

    if (allowFulfillment && (includeAll || selectedType == MediaType.manga)) {
      tasks.add(
        _searchFulfillmentKind(
          ServiceInstanceKind.inkarr,
          MediaType.manga,
          providerId: providerId,
          query: query,
          page: page,
          allowAdult: allowAdult,
        ),
      );
    }

    if (allowFulfillment && (includeAll || selectedType == MediaType.audio)) {
      tasks.add(
        _searchFulfillmentKind(
          ServiceInstanceKind.phonarr,
          MediaType.audio,
          providerId: providerId,
          query: query,
          page: page,
          allowAdult: allowAdult,
        ),
      );
    }

    final batches = await Future.wait(tasks);
    final results = <CatalogItem>[for (final batch in batches) ...batch];

    if (!filterByProvider) {
      return results;
    }
    return results
        .where((item) => item.id.providerId.toLowerCase() == providerId)
        .toList(growable: false);
  }

  Future<List<CatalogItem>> _fetchBrowseItems({
    MediaType? mediaType,
    String? providerId,
    String? query,
    required int page,
    required int limit,
    required bool allowAdult,
  }) async {
    if (query != null && query.isNotEmpty) {
      return _fetchSearchItems(
        query: query,
        normalizedType: mediaType?.wireValue ?? 'all',
        providerId: providerId,
        allowAdult: allowAdult,
        page: page,
      );
    }
    if (providerId == 'tmdb' && tmdbClient != null) {
      if (mediaType == MediaType.tv) {
        return tmdbClient!.discoverTv(page: page, allowAdult: allowAdult);
      }
      return tmdbClient!.discoverMovies(page: page, allowAdult: allowAdult);
    }
    if (providerId == 'anilist' &&
        anilistClient != null &&
        config.anilistEnabled) {
      return anilistClient!.discover(
        mediaType: mediaType ?? MediaType.anime,
        page: page,
        perPage: limit,
        allowAdult: allowAdult,
      );
    }
    if (mediaType == MediaType.movie && tmdbClient != null) {
      return tmdbClient!.discoverMovies(page: page, allowAdult: allowAdult);
    }
    if (mediaType == MediaType.tv && tmdbClient != null) {
      return tmdbClient!.discoverTv(page: page, allowAdult: allowAdult);
    }
    if (mediaType == MediaType.anime &&
        anilistClient != null &&
        config.anilistEnabled) {
      return anilistClient!.discover(
        mediaType: MediaType.anime,
        page: page,
        perPage: limit,
        allowAdult: allowAdult,
      );
    }
    if (mediaType == MediaType.audio) {
      return _browseFulfillmentKind(
        ServiceInstanceKind.phonarr,
        MediaType.audio,
        providerId: providerId,
        page: page,
        limit: limit,
        allowAdult: allowAdult,
      );
    }
    if (mediaType == MediaType.manga) {
      return _browseFulfillmentKind(
        ServiceInstanceKind.inkarr,
        MediaType.manga,
        providerId: providerId,
        page: page,
        limit: limit,
        allowAdult: allowAdult,
      );
    }
    return const <CatalogItem>[];
  }

  Future<List<CatalogItem>> _browseFulfillmentKind(
    ServiceInstanceKind kind,
    MediaType mediaType, {
    String? providerId,
    int page = 1,
    int limit = 24,
    required bool allowAdult,
  }) async {
    final eligible = database
        .listInstances(kind: kind, enabled: true)
        .where((instance) => !instance.isAdult || allowAdult);
    final batches = await Future.wait(
      eligible.map((instance) async {
        final client = integrationService.createFulfillmentClient(instance);
        try {
          final items = await client.browseCatalog(
            providerId: providerId,
            page: page,
            limit: limit,
          );
          final mapped = <CatalogItem>[];
          for (final item in items) {
            final canonicalId = CanonicalMediaId(
              mediaType: mediaType,
              providerId: item.providerId.toLowerCase(),
              externalId: item.externalId,
            );
            final isAdult =
                instance.isAdult ||
                AdultPolicy.isAdultRating(item.contentRating) ||
                _isLocallyAdult(canonicalId);
            if (isAdult && !allowAdult) {
              continue;
            }
            final coverUrl = item.coverRef != null
                ? coverStore.registerCover(
                    mediaId: canonicalId,
                    isAdult: isAdult,
                    instanceId: instance.id,
                    fulfillmentCoverRef: item.coverRef,
                  )
                : null;
            mapped.add(
              CatalogItem(
                id: canonicalId,
                title: item.title,
                subtitle: item.subtitle,
                creators: item.creators,
                tags: item.tags,
                language: item.language,
                contentRating: ContentRating.parseOrUnknown(item.contentRating),
                isAdult: isAdult,
                coverRef: coverUrl,
                canonicalUrl: item.canonicalUrl,
                metrics: item.metrics,
              ),
            );
          }
          return mapped;
        } on Object {
          // Ignore unreachable instance.
          return const <CatalogItem>[];
        } finally {
          client.close();
        }
      }),
    );
    return <CatalogItem>[for (final batch in batches) ...batch];
  }

  Future<List<CatalogItem>> _searchFulfillmentKind(
    ServiceInstanceKind kind,
    MediaType mediaType, {
    String? providerId,
    required String query,
    required int page,
    required bool allowAdult,
  }) async {
    final eligible = database
        .listInstances(kind: kind, enabled: true)
        .where((instance) => !instance.isAdult || allowAdult);
    final batches = await Future.wait(
      eligible.map((instance) async {
        final client = integrationService.createFulfillmentClient(instance);
        try {
          final items = await client.searchCatalog(
            query: query,
            providerId: providerId,
            page: page,
          );
          final mapped = <CatalogItem>[];
          for (final item in items) {
            final canonicalId = CanonicalMediaId(
              mediaType: mediaType,
              providerId: item.providerId.toLowerCase(),
              externalId: item.externalId,
            );
            final isAdult =
                instance.isAdult ||
                AdultPolicy.isAdultRating(item.contentRating) ||
                _isLocallyAdult(canonicalId);
            if (isAdult && !allowAdult) {
              continue;
            }
            final coverUrl = item.coverRef != null
                ? coverStore.registerCover(
                    mediaId: canonicalId,
                    isAdult: isAdult,
                    instanceId: instance.id,
                    fulfillmentCoverRef: item.coverRef,
                  )
                : null;
            mapped.add(
              CatalogItem(
                id: canonicalId,
                title: item.title,
                subtitle: item.subtitle,
                creators: item.creators,
                tags: item.tags,
                language: item.language,
                contentRating: ContentRating.parseOrUnknown(item.contentRating),
                isAdult: isAdult,
                coverRef: coverUrl,
                canonicalUrl: item.canonicalUrl,
                metrics: item.metrics,
              ),
            );
          }
          return mapped;
        } on Object {
          // Ignore unreachable instance.
          return const <CatalogItem>[];
        } finally {
          client.close();
        }
      }),
    );
    return <CatalogItem>[for (final batch in batches) ...batch];
  }

  Future<CatalogDetail?> _fetchFulfillmentDetail({
    required CanonicalMediaId mediaId,
    required bool allowAdult,
  }) async {
    final kind = mediaId.mediaType == MediaType.audio
        ? ServiceInstanceKind.phonarr
        : ServiceInstanceKind.inkarr;
    for (final instance in database.listInstances(kind: kind, enabled: true)) {
      if (instance.isAdult && !allowAdult) {
        continue;
      }
      final client = integrationService.createFulfillmentClient(instance);
      try {
        final detail = await client.getCatalogItem(
          mediaId.providerId,
          mediaId.externalId,
        );
        final isAdult =
            instance.isAdult ||
            AdultPolicy.isAdultRating(detail.contentRating) ||
            _isLocallyAdult(mediaId);
        final coverUrl = detail.coverRef != null
            ? coverStore.registerCover(
                mediaId: mediaId,
                isAdult: isAdult,
                instanceId: instance.id,
                fulfillmentCoverRef: detail.coverRef,
              )
            : null;
        return CatalogDetail(
          id: mediaId,
          title: detail.title,
          subtitle: detail.subtitle,
          overview: detail.description,
          creators: detail.creators,
          tags: detail.tags,
          language: detail.language,
          contentRating: ContentRating.parseOrUnknown(detail.contentRating),
          isAdult: isAdult,
          coverRef: coverUrl,
          canonicalUrl: detail.canonicalUrl,
          releaseDate: detail.releaseDate,
          metrics: detail.metrics,
          previewRefs: detail.previewRefs,
          audioPreviewRef: detail.audioPreviewRef,
          unitCount: detail.unitCount,
        );
      } on NotFoundError {
        continue;
      } on Object {
        continue;
      } finally {
        client.close();
      }
    }
    return null;
  }

  bool _isItemAdult(CatalogItem item) =>
      item.isAdult || _isLocallyAdult(item.id);

  bool _isLocallyAdult(CanonicalMediaId mediaId) =>
      coverStore.isCanonicalMediaAdult(mediaId);

  Map<String, Object?> _serializeCatalogItem(
    CatalogItem item, {
    required bool effectiveAdult,
    bool? isAdultOverride,
  }) {
    final effectiveItemIsAdult = isAdultOverride ?? _isItemAdult(item);
    String? coverUrl;
    if (item.coverRef != null && item.coverRef!.isNotEmpty) {
      if (item.coverRef!.startsWith('/api/v1/covers/')) {
        coverUrl = item.coverRef;
      } else {
        coverUrl = coverStore.registerCover(
          mediaId: item.id,
          isAdult: effectiveItemIsAdult,
          remoteUrl: item.coverRef,
        );
      }
    }
    final availability = _resolveAvailability(
      item.id,
      effectiveAdult: effectiveAdult,
    );
    final libraryItem = database.getLibraryItem(item.id);
    final links = <Map<String, Object?>>[];
    if (libraryItem != null &&
        (!libraryItem.isAdult || effectiveAdult) &&
        libraryItem.playbackUrl != null &&
        libraryItem.playbackUrl!.isNotEmpty) {
      final instance = libraryItem.instanceId != null
          ? database.getInstanceById(libraryItem.instanceId!)
          : null;
      links.add(<String, Object?>{
        'label': instance != null ? 'Open in ${instance.name}' : 'Open',
        'service': instance?.name ?? (libraryItem.instanceId ?? 'media-server'),
        'url': libraryItem.playbackUrl,
      });
    }
    final serialized = PortalSerializers.mediaItem(
      item,
      coverUrl: coverUrl,
      availabilityStatus: availability,
      supportsReleasePicker:
          item.id.mediaType == MediaType.manga ||
          item.id.mediaType == MediaType.audio,
      mediaServerLinks: links,
    );
    if (effectiveItemIsAdult) {
      serialized['isAdult'] = true;
    }
    return serialized;
  }

  String _resolveAvailability(
    CanonicalMediaId mediaId, {
    required bool effectiveAdult,
  }) {
    final libraryItem = database.getLibraryItem(mediaId);
    if (libraryItem != null && (!libraryItem.isAdult || effectiveAdult)) {
      return 'available';
    }
    final activeRequest = database.findActiveRequestForMedia(
      mediaId,
      allowAdult: effectiveAdult,
    );
    if (activeRequest != null) {
      return activeRequest.status == RequestStatus.pending
          ? 'pending'
          : 'requested';
    }
    return 'none';
  }

  static String _formatBytes(int bytes) {
    if (bytes <= 0) {
      return '0 B';
    }
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}
