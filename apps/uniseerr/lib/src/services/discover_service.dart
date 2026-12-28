import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:logging/logging.dart';
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:uniseerr_providers/uniseerr_providers.dart';

import '../clients/anilist_client.dart';
import '../clients/tmdb_client.dart';
import '../config/uniseerr_config.dart';
import '../domain/adult_policy.dart';
import '../domain/media_identity.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'cover_store.dart';
import 'integration_service.dart';
import 'metadata_extension_service.dart';
import 'portal_serializers.dart';

final class _CachedDiscoverRails {
  const _CachedDiscoverRails({
    required this.rails,
    required this.totalRails,
    required this.hasMoreRails,
  });

  final List<Map<String, Object?>> rails;
  final int totalRails;
  final bool hasMoreRails;
}

final class _DiscoverRailTask {
  const _DiscoverRailTask({
    this.extension,
    this.rail,
    this.fulfillmentKind,
    this.fulfillmentMediaType,
  });

  final DiscoverableExtension? extension;
  final MetadataRailDefinition? rail;
  final ServiceInstanceKind? fulfillmentKind;
  final MediaType? fulfillmentMediaType;
}

/// Unified multi-domain discovery, omnisearch, provider browse, item detail,
/// and interactive release search backed by SFW/adult-partitioned [TtlCache].
class DiscoverService {
  static const int defaultRailLimit = 6;
  static const int maxRailLimit = 24;
  static const int defaultExtensionConcurrency = 4;
  static const Duration defaultExtensionTimeout = Duration(seconds: 6);

  DiscoverService({
    required this.database,
    required this.config,
    required this.integrationService,
    required this.coverStore,
    this.metadataExtensionService,
    this.tmdbClient,
    this.anilistClient,
    this.extensionTimeout = defaultExtensionTimeout,
    this.extensionConcurrency = defaultExtensionConcurrency,
    TtlCache<String, Object?>? cache,
    SecretRedactor? redactor,
    Logger? logger,
  }) : cache =
           cache ??
           TtlCache<String, Object?>(
             maxEntries: 500,
             defaultTtl: const Duration(minutes: 5),
           ),
       _extensionGate = ConcurrencyGate(extensionConcurrency),
       _redactor = redactor ?? SecretRedactor(),
       _logger = logger ?? Logger('uniseerr.discover');

  final UniseerrDatabase database;
  final UniseerrConfig config;
  final IntegrationService integrationService;
  final CoverStore coverStore;
  final MetadataExtensionService? metadataExtensionService;
  final TmdbClient? tmdbClient;
  final AniListClient? anilistClient;
  final Duration extensionTimeout;
  final int extensionConcurrency;
  final ConcurrencyGate _extensionGate;
  final TtlCache<String, Object?> cache;
  final SecretRedactor _redactor;
  final Logger _logger;

  bool get _useExtensionCatalog =>
      tmdbClient == null &&
      anilistClient == null &&
      metadataExtensionService != null;

  /// Clears all cached discovery responses (called when adult policy or
  /// installed extensions change).
  void invalidateCache() => cache.clear();

  /// Returns safe public metadata for enabled, approved discovery providers
  /// respecting [AdultPolicy].
  Future<List<Map<String, Object?>>> listProviders({
    required bool serverAllowAdult,
    required bool userAllowAdult,
  }) async {
    final service = metadataExtensionService;
    if (service == null) {
      return const <Map<String, Object?>>[];
    }
    final effectiveAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    );
    return service.listDiscoverProviders(allowAdult: effectiveAdult);
  }

  /// Returns unified discovery rails partitioned strictly by
  /// [AdultPolicy.cacheScope].
  Future<Map<String, Object?>> discover({
    required String filter,
    required bool serverAllowAdult,
    required bool userAllowAdult,
    int page = 1,
    int railOffset = 0,
    int railLimit = defaultRailLimit,
  }) async {
    if (railOffset < 0) {
      throw const ValidationError(
        'Query parameter "railOffset" must be a non-negative integer.',
      );
    }
    if (railLimit < 1 || railLimit > maxRailLimit) {
      throw const ValidationError(
        'Query parameter "railLimit" must be an integer between 1 and $maxRailLimit.',
      );
    }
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
    final enabledDomains = PortalSerializers.readEnabledDomains(database)
        .toSet();
    final requestedType = normalizedFilter == 'all'
        ? null
        : MediaType.tryParse(normalizedFilter);
    if (normalizedFilter != 'all' && requestedType == null) {
      return const <String, Object?>{
        'rails': <Map<String, Object?>>[],
        'items': <Map<String, Object?>>[],
        'failedProviders': <Map<String, Object?>>[],
        'providerCounts': <String, int>{},
        'totalRails': 0,
        'hasMoreRails': false,
      };
    }
    if (requestedType != null && !enabledDomains.contains(requestedType)) {
      return const <String, Object?>{
        'rails': <Map<String, Object?>>[],
        'items': <Map<String, Object?>>[],
        'failedProviders': <Map<String, Object?>>[],
        'providerCounts': <String, int>{},
        'totalRails': 0,
        'hasMoreRails': false,
      };
    }
    final cacheKey = railOffset == 0 && railLimit == defaultRailLimit
        ? jsonEncode(<Object?>[scope, 'discover', normalizedFilter, page])
        : jsonEncode(<Object?>[
            scope,
            'discover',
            normalizedFilter,
            page,
            railOffset,
            railLimit,
          ]);
    final cached = cache.get(cacheKey);
    List<Map<String, Object?>> rails;
    List<Map<String, Object?>> failedProviders = const <Map<String, Object?>>[];
    int totalRails;
    bool hasMoreRails;
    if (cached is _CachedDiscoverRails) {
      rails = cached.rails;
      totalRails = cached.totalRails;
      hasMoreRails = cached.hasMoreRails;
    } else if (cached is List<Map<String, Object?>>) {
      rails = cached;
      totalRails = cached.length;
      hasMoreRails = false;
    } else if (_useExtensionCatalog) {
      final fetched = await _fetchExtensionDiscoverRails(
        normalizedFilter: normalizedFilter,
        enabledDomains: enabledDomains,
        allowAdult: effectiveAdult,
        page: page,
        railOffset: railOffset,
        railLimit: railLimit,
      );
      rails = fetched.rails;
      failedProviders = fetched.failedProviders;
      totalRails = fetched.totalRails;
      hasMoreRails = fetched.hasMoreRails;
      if (failedProviders.isEmpty) {
        cache.set(
          cacheKey,
          _CachedDiscoverRails(
            rails: rails,
            totalRails: totalRails,
            hasMoreRails: hasMoreRails,
          ),
        );
      }
    } else {
      final fetched = await _fetchDiscoverRails(
        normalizedFilter: normalizedFilter,
        enabledDomains: enabledDomains,
        allowAdult: effectiveAdult,
        page: page,
      );
      rails = fetched.rails;
      failedProviders = fetched.failedProviders;
      totalRails = rails.length;
      hasMoreRails = false;
      if (failedProviders.isEmpty) {
        cache.set(cacheKey, rails);
      }
    }

    final libraryCache = <CanonicalMediaId, LibraryItemRecord?>{};
    final overlaidRails = <Map<String, Object?>>[];
    final flatItems = <Map<String, Object?>>[];
    final providerCounts = <String, int>{};
    for (final rail in rails) {
      final rawItems = rail['items'] as List<CatalogItem>;
      final visible = <Map<String, Object?>>[];
      for (final item in rawItems) {
        if (!enabledDomains.contains(item.id.mediaType)) {
          continue;
        }
        if (requestedType != null && item.id.mediaType != requestedType) {
          continue;
        }
        final itemIsAdult = _isItemAdult(item, libraryCache: libraryCache);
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
          libraryCache: libraryCache,
        );
        visible.add(serialized);
        flatItems.add(serialized);
        final providerKey = item.id.providerId.toLowerCase();
        providerCounts[providerKey] = (providerCounts[providerKey] ?? 0) + 1;
      }
      if (visible.isNotEmpty) {
        overlaidRails.add(<String, Object?>{
          'id': rail['id'],
          'title': rail['title'],
          if (rail['providerId'] != null) 'providerId': rail['providerId'],
          if (rail['mediaType'] != null) 'mediaType': rail['mediaType'],
          'items': visible,
        });
      }
    }

    return <String, Object?>{
      'rails': overlaidRails,
      'items': flatItems,
      'failedProviders': failedProviders,
      'providerCounts': providerCounts,
      'totalRails': totalRails,
      'hasMoreRails': hasMoreRails,
    };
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
    final result = await searchWithStatus(
      query: query,
      mediaTypeFilter: mediaTypeFilter,
      providerId: providerId,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
      page: page,
    );
    return result.response;
  }

  /// Performs unified omnisearch and also reports whether any upstream search
  /// failed so callers (such as baseline watch-rule seeding) avoid treating
  /// transient outages as genuine empty result sets.
  Future<({Map<String, Object?> response, bool hasUpstreamError})>
  searchWithStatus({
    required String query,
    String? mediaTypeFilter,
    String? providerId,
    required bool serverAllowAdult,
    required bool userAllowAdult,
    int page = 1,
  }) async {
    final trimmedQuery = query.trim();
    if (trimmedQuery.isEmpty) {
      return (
        response: const <String, Object?>{
          'items': <Map<String, Object?>>[],
          'total': 0,
        },
        hasUpstreamError: false,
      );
    }
    final effectiveAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    );
    final scope = AdultPolicy.cacheScope(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    );
    final rawType = mediaTypeFilter?.trim().toLowerCase();
    final normalizedType = (rawType == null || rawType.isEmpty)
        ? 'all'
        : rawType;
    final parsedType = normalizedType == 'all'
        ? null
        : MediaType.tryParse(normalizedType);
    final enabledDomains = PortalSerializers.readEnabledDomains(database)
        .toSet();
    if (normalizedType != 'all' &&
        (parsedType == null || !enabledDomains.contains(parsedType))) {
      return (
        response: const <String, Object?>{
          'items': <Map<String, Object?>>[],
          'total': 0,
        },
        hasUpstreamError: false,
      );
    }
    final normalizedProvider = providerId?.trim().toLowerCase();
    final providerSegment =
        normalizedProvider != null && normalizedProvider.isNotEmpty
        ? normalizedProvider
        : 'any';
    final cacheKey = jsonEncode(<Object?>[
      scope,
      'search',
      normalizedType,
      providerSegment,
      page,
      trimmedQuery,
    ]);
    final cached = cache.get(cacheKey);
    List<CatalogItem> items;
    var hasUpstreamError = false;
    var failedProviders = const <Map<String, Object?>>[];
    if (cached is List<CatalogItem>) {
      items = cached;
    } else {
      final fetched = await _fetchSearchItems(
        query: trimmedQuery,
        normalizedType: normalizedType,
        providerId: normalizedProvider,
        enabledDomains: enabledDomains,
        allowAdult: effectiveAdult,
        page: page,
      );
      items = fetched.items;
      hasUpstreamError = fetched.hasUpstreamError;
      failedProviders = fetched.failedProviders;
      if (!hasUpstreamError) {
        cache.set(cacheKey, items);
      }
    }

    final libraryCache = <CanonicalMediaId, LibraryItemRecord?>{};
    final visible = <Map<String, Object?>>[];
    final providerCounts = <String, int>{};
    for (final item in items) {
      if (!enabledDomains.contains(item.id.mediaType)) {
        continue;
      }
      if (parsedType != null && item.id.mediaType != parsedType) {
        continue;
      }
      if (normalizedProvider != null &&
          normalizedProvider.isNotEmpty &&
          item.id.providerId.toLowerCase() != normalizedProvider) {
        continue;
      }
      final itemIsAdult = _isItemAdult(item, libraryCache: libraryCache);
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
          libraryCache: libraryCache,
        ),
      );
      final providerKey = item.id.providerId.toLowerCase();
      providerCounts[providerKey] = (providerCounts[providerKey] ?? 0) + 1;
    }
    return (
      response: <String, Object?>{
        'items': visible,
        'total': visible.length,
        'failedProviders': failedProviders,
        'providerCounts': providerCounts,
      },
      hasUpstreamError: hasUpstreamError,
    );
  }

  /// Browses items from a specific provider, rail, or media type.
  Future<Map<String, Object?>> browseCatalog({
    String? mediaTypeFilter,
    String? providerId,
    String? rail,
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
    final rawType = mediaTypeFilter?.trim().toLowerCase();
    final normalizedType = (rawType == null || rawType.isEmpty)
        ? 'all'
        : rawType;
    final parsedType = normalizedType == 'all'
        ? null
        : MediaType.tryParse(normalizedType);
    final enabledDomains = PortalSerializers.readEnabledDomains(database)
        .toSet();
    if (normalizedType != 'all' &&
        (parsedType == null || !enabledDomains.contains(parsedType))) {
      return const <String, Object?>{
        'items': <Map<String, Object?>>[],
        'failedProviders': <Map<String, Object?>>[],
      };
    }
    final normalizedProvider = providerId?.trim().toLowerCase();
    final providerSegment =
        normalizedProvider != null && normalizedProvider.isNotEmpty
        ? normalizedProvider
        : 'any';
    final normalizedRail = rail?.trim() ?? '';
    final normalizedQuery = query?.trim() ?? '';
    final cacheKey = normalizedRail.isEmpty
        ? jsonEncode(<Object?>[
            scope,
            'browse',
            normalizedType,
            providerSegment,
            normalizedQuery,
            page,
            limit,
          ])
        : jsonEncode(<Object?>[
            scope,
            'browse',
            normalizedType,
            providerSegment,
            normalizedRail,
            normalizedQuery,
            page,
            limit,
          ]);
    final cached = cache.get(cacheKey);
    List<CatalogItem> items;
    var failedProviders = const <Map<String, Object?>>[];
    if (cached is List<CatalogItem>) {
      items = cached;
    } else {
      final fetched = await _fetchBrowseItems(
        mediaType: parsedType,
        providerId: normalizedProvider != null && normalizedProvider.isNotEmpty
            ? normalizedProvider
            : null,
        rail: normalizedRail.isNotEmpty ? normalizedRail : null,
        query: normalizedQuery,
        enabledDomains: enabledDomains,
        page: page,
        limit: limit,
        allowAdult: effectiveAdult,
      );
      items = fetched.items;
      failedProviders = fetched.failedProviders;
      if (failedProviders.isEmpty) {
        cache.set(cacheKey, items);
      }
    }
    final libraryCache = <CanonicalMediaId, LibraryItemRecord?>{};
    final visible = <Map<String, Object?>>[];
    for (final item in items) {
      if (!enabledDomains.contains(item.id.mediaType)) {
        continue;
      }
      if (parsedType != null && item.id.mediaType != parsedType) {
        continue;
      }
      if (normalizedProvider != null &&
          normalizedProvider.isNotEmpty &&
          item.id.providerId.toLowerCase() != normalizedProvider) {
        continue;
      }
      final itemIsAdult = _isItemAdult(item, libraryCache: libraryCache);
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
          libraryCache: libraryCache,
        ),
      );
    }
    return <String, Object?>{
      'items': visible,
      'failedProviders': failedProviders,
    };
  }

  /// Fetches full item detail while enforcing [AdultPolicy] and enabled domains.
  Future<Map<String, Object?>> getItemDetail({
    required CanonicalMediaId mediaId,
    required bool serverAllowAdult,
    required bool userAllowAdult,
  }) async {
    final effectiveAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    );
    final enabledDomains = PortalSerializers.readEnabledDomains(database)
        .toSet();
    if (!enabledDomains.contains(mediaId.mediaType)) {
      throw ForbiddenError(
        'Media domain "${mediaId.mediaType.wireValue}" is currently disabled.',
        code: 'domain_disabled',
      );
    }
    final libraryCache = <CanonicalMediaId, LibraryItemRecord?>{};
    if (!AdultPolicy.canView(
      isAdult: _isLocallyAdult(mediaId, libraryCache: libraryCache),
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    )) {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }
    CatalogDetail? detail;

    if (_useExtensionCatalog ||
        (metadataExtensionService != null &&
            mediaId.providerId != 'tmdb' &&
            mediaId.providerId != 'anilist')) {
      detail = await _fetchExtensionDetail(
        mediaId: mediaId,
        allowAdult: effectiveAdult,
      );
    } else if (mediaId.providerId == 'tmdb' &&
        (mediaId.mediaType == MediaType.movie ||
            mediaId.mediaType == MediaType.tv) &&
        tmdbClient != null) {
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
        (mediaId.mediaType == MediaType.anime ||
            mediaId.mediaType == MediaType.manga) &&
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
    }

    if (detail == null &&
        (mediaId.mediaType == MediaType.manga ||
            mediaId.mediaType == MediaType.audio)) {
      detail = await _fetchFulfillmentDetail(
        mediaId: mediaId,
        allowAdult: effectiveAdult,
        libraryCache: libraryCache,
      );
    }

    if (detail == null) {
      throw NotFoundError('Catalog item "${mediaId.key}" was not found.');
    }
    libraryCache.clear();
    final effectiveItemIsAdult =
        detail.isAdult || _isLocallyAdult(mediaId, libraryCache: libraryCache);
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
      libraryCache: libraryCache,
    );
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
        } on Object catch (error) {
          _logger.warning(
            'Release search failed on instance=${instance.id}: '
            '${_redactor.redactString(error.toString())}',
          );
          return const <Map<String, Object?>>[];
        } finally {
          client.close();
        }
      }),
    );
    return <Map<String, Object?>>[for (final batch in batches) ...batch];
  }

  Future<
    ({
      List<Map<String, Object?>> rails,
      List<Map<String, Object?>> failedProviders,
      int totalRails,
      bool hasMoreRails,
    })
  >
  _fetchExtensionDiscoverRails({
    required String normalizedFilter,
    required Set<MediaType> enabledDomains,
    required bool allowAdult,
    required int page,
    required int railOffset,
    required int railLimit,
  }) async {
    final service = metadataExtensionService!;
    final includeAll = normalizedFilter == 'all';
    final requestedType = includeAll
        ? null
        : MediaType.tryParse(normalizedFilter);
    final extensions = await service.listDiscoverableExtensions(
      allowAdult: allowAdult,
      requireShowInDiscover: true,
    );
    final allTasks = <_DiscoverRailTask>[];
    for (final extension in extensions) {
      if (!service.isConfigured(extension.record)) {
        continue;
      }
      if (extension.manifest.rails.isNotEmpty) {
        for (final rail in extension.manifest.rails) {
          if (!allowAdult && rail.adultOnly) {
            continue;
          }
          final railMediaType = MediaType.tryParse(rail.mediaType);
          if (!_railMatchesDiscoverFilter(
            extension,
            railMediaType: railMediaType,
            requestedType: requestedType,
            enabledDomains: enabledDomains,
          )) {
            continue;
          }
          allTasks.add(_DiscoverRailTask(extension: extension, rail: rail));
        }
      } else {
        if (requestedType != null &&
            extension.manifest.media.isNotEmpty &&
            !extension.manifest.media.contains(requestedType.wireValue)) {
          continue;
        }
        final fallbackMediaType =
            requestedType ??
            _firstEnabledManifestMediaType(extension, enabledDomains);
        if (extension.manifest.media.isNotEmpty && fallbackMediaType == null) {
          continue;
        }
        if (fallbackMediaType != null &&
            !enabledDomains.contains(fallbackMediaType)) {
          continue;
        }
        allTasks.add(
          _DiscoverRailTask(
            extension: extension,
            rail: MetadataRailDefinition(
              id: 'default',
              label: extension.record.name,
              mediaType: fallbackMediaType?.wireValue,
            ),
          ),
        );
      }
    }

    if (enabledDomains.contains(MediaType.manga) &&
        (includeAll || requestedType == MediaType.manga) &&
        database
            .listInstances(kind: ServiceInstanceKind.inkarr, enabled: true)
            .any((instance) => !instance.isAdult || allowAdult)) {
      allTasks.add(
        const _DiscoverRailTask(
          fulfillmentKind: ServiceInstanceKind.inkarr,
          fulfillmentMediaType: MediaType.manga,
        ),
      );
    }
    if (enabledDomains.contains(MediaType.audio) &&
        (includeAll || requestedType == MediaType.audio) &&
        database
            .listInstances(kind: ServiceInstanceKind.phonarr, enabled: true)
            .any((instance) => !instance.isAdult || allowAdult)) {
      allTasks.add(
        const _DiscoverRailTask(
          fulfillmentKind: ServiceInstanceKind.phonarr,
          fulfillmentMediaType: MediaType.audio,
        ),
      );
    }

    final totalRails = allTasks.length;
    final endIndex = min(totalRails, railOffset + railLimit);
    final selectedTasks = railOffset >= totalRails
        ? const <_DiscoverRailTask>[]
        : allTasks.sublist(railOffset, endIndex);
    final hasMoreRails = endIndex < totalRails;
    final failedById = <String, String>{};

    final resolved = await Future.wait(
      selectedTasks.map((task) async {
        if (task.extension != null && task.rail != null) {
          final extension = task.extension!;
          final rail = task.rail!;
          return _extensionGate.run(() async {
            final railMediaType =
                MediaType.tryParse(rail.mediaType) ?? requestedType;
            final input = <String, Object?>{
              ...rail.params,
              'rail': rail.id,
              'page': page,
              'allowAdult': allowAdult,
              if (!allowAdult) 'isAdult': false,
              if (railMediaType != null) ...<String, Object?>{
                'mediaType': railMediaType.wireValue,
                'type': railMediaType.wireValue.toUpperCase(),
              },
            };
            final result = await _invokeExtensionSafely(
              extension,
              'browse',
              input,
              fallbackMediaType: railMediaType,
              allowAdult: allowAdult,
              enabledDomains: enabledDomains,
              failedById: failedById,
            );
            if (result.items.isEmpty) {
              return null;
            }
            return <String, Object?>{
              'id': '${extension.record.id}:${rail.id}',
              'title': rail.label,
              'providerId': extension.record.id,
              if (railMediaType != null) 'mediaType': railMediaType.wireValue,
              'items': result.items,
            };
          });
        }
        final kind = task.fulfillmentKind!;
        final mediaType = task.fulfillmentMediaType!;
        final items = await _queryFulfillmentKind(
          kind,
          mediaType,
          page: page,
          allowAdult: allowAdult,
        );
        if (items.isEmpty) {
          return null;
        }
        return <String, Object?>{
          'id': kind == ServiceInstanceKind.inkarr
              ? 'inkarr-manga'
              : 'phonarr-audio',
          'title': kind == ServiceInstanceKind.inkarr
              ? 'Inkarr Comics & Manga'
              : 'Phonarr Audio & Voiceworks',
          'mediaType': mediaType.wireValue,
          'items': items,
        };
      }),
    );

    return (
      rails: <Map<String, Object?>>[for (final rail in resolved) ?rail],
      failedProviders: _serializeFailedProviders(failedById),
      totalRails: totalRails,
      hasMoreRails: hasMoreRails,
    );
  }

  Future<
    ({
      List<Map<String, Object?>> rails,
      List<Map<String, Object?>> failedProviders,
    })
  >
  _fetchDiscoverRails({
    required String normalizedFilter,
    required Set<MediaType> enabledDomains,
    required bool allowAdult,
    required int page,
  }) async {
    final includeAll = normalizedFilter == 'all';
    final selectedType = includeAll
        ? null
        : MediaType.tryParse(normalizedFilter);
    final tasks = <Future<Map<String, Object?>?>>[];
    final failedById = <String, String>{};

    bool shouldFetch(MediaType type) =>
        enabledDomains.contains(type) && (includeAll || selectedType == type);

    if (tmdbClient != null) {
      if (shouldFetch(MediaType.movie)) {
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
          } on Object catch (error) {
            failedById.putIfAbsent('tmdb', () => _safeShortError(error));
            _logger.warning(
              'TMDB movie discovery failed: '
              '${_redactor.redactString(error.toString())}',
            );
            return null;
          }
        }());
      }
      if (shouldFetch(MediaType.tv)) {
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
          } on Object catch (error) {
            failedById.putIfAbsent('tmdb', () => _safeShortError(error));
            _logger.warning(
              'TMDB TV discovery failed: '
              '${_redactor.redactString(error.toString())}',
            );
            return null;
          }
        }());
      }
    }

    if (anilistClient != null && config.anilistEnabled) {
      if (shouldFetch(MediaType.anime)) {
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
          } on Object catch (error) {
            failedById.putIfAbsent('anilist', () => _safeShortError(error));
            _logger.warning(
              'AniList anime discovery failed: '
              '${_redactor.redactString(error.toString())}',
            );
            return null;
          }
        }());
      }
      if (shouldFetch(MediaType.manga)) {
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
          } on Object catch (error) {
            failedById.putIfAbsent('anilist', () => _safeShortError(error));
            _logger.warning(
              'AniList manga discovery failed: '
              '${_redactor.redactString(error.toString())}',
            );
            return null;
          }
        }());
      }
    }

    if (metadataExtensionService != null) {
      final thirdParty =
          (await metadataExtensionService!.listDiscoverableExtensions(
            allowAdult: allowAdult,
            requireShowInDiscover: true,
          )).where(
            (ext) =>
                ext.record.id != 'tmdb' &&
                ext.record.id != 'anilist' &&
                metadataExtensionService!.isConfigured(ext.record),
          );
      for (final extension in thirdParty) {
        final fallbackMediaType =
            selectedType ??
            _firstEnabledManifestMediaType(extension, enabledDomains);
        if (extension.manifest.rails.isEmpty &&
            !_railMatchesDiscoverFilter(
              extension,
              railMediaType: null,
              requestedType: selectedType,
              enabledDomains: enabledDomains,
            )) {
          continue;
        }
        final rails = extension.manifest.rails.isNotEmpty
            ? extension.manifest.rails
            : <MetadataRailDefinition>[
                MetadataRailDefinition(
                  id: 'default',
                  label: extension.record.name,
                  mediaType: fallbackMediaType?.wireValue,
                ),
              ];
        for (final rail in rails) {
          if (!allowAdult && rail.adultOnly) {
            continue;
          }
          final railMediaType = MediaType.tryParse(rail.mediaType);
          if (!_railMatchesDiscoverFilter(
            extension,
            railMediaType: railMediaType,
            requestedType: selectedType,
            enabledDomains: enabledDomains,
          )) {
            continue;
          }
          tasks.add(
            _extensionGate.run(() async {
              final result = await _invokeExtensionSafely(
                extension,
                'browse',
                <String, Object?>{
                  ...rail.params,
                  'rail': rail.id,
                  'page': page,
                  'allowAdult': allowAdult,
                  if (!allowAdult) 'isAdult': false,
                  if (railMediaType != null) ...<String, Object?>{
                    'mediaType': railMediaType.wireValue,
                    'type': railMediaType.wireValue.toUpperCase(),
                  },
                },
                fallbackMediaType: railMediaType ?? selectedType,
                allowAdult: allowAdult,
                enabledDomains: enabledDomains,
                failedById: failedById,
              );
              if (result.items.isEmpty) {
                return null;
              }
              return <String, Object?>{
                'id': '${extension.record.id}:${rail.id}',
                'title': rail.label,
                'providerId': extension.record.id,
                if (railMediaType != null) 'mediaType': railMediaType.wireValue,
                'items': result.items,
              };
            }),
          );
        }
      }
    }

    if (shouldFetch(MediaType.manga)) {
      tasks.add(() async {
        final inkarrItems = await _queryFulfillmentKind(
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

    if (shouldFetch(MediaType.audio)) {
      tasks.add(() async {
        final phonarrItems = await _queryFulfillmentKind(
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
    return (
      rails: <Map<String, Object?>>[for (final rail in resolved) ?rail],
      failedProviders: _serializeFailedProviders(failedById),
    );
  }

  Future<
    ({
      List<CatalogItem> items,
      bool hasUpstreamError,
      List<Map<String, Object?>> failedProviders,
    })
  >
  _fetchSearchItems({
    required String query,
    required String normalizedType,
    String? providerId,
    required Set<MediaType> enabledDomains,
    required bool allowAdult,
    required int page,
  }) async {
    final includeAll = normalizedType == 'all';
    final selectedType = includeAll ? null : MediaType.tryParse(normalizedType);
    final filterByProvider = providerId != null && providerId.isNotEmpty;
    final tasks = <Future<List<CatalogItem>>>[];
    final failedById = <String, String>{};
    var hasUpstreamError = false;

    bool shouldFetch(MediaType type) =>
        enabledDomains.contains(type) && (includeAll || selectedType == type);

    if (_useExtensionCatalog) {
      final service = metadataExtensionService!;
      final extensions = await service.listDiscoverableExtensions(
        allowAdult: allowAdult,
        requireShowInDiscover: false,
      );
      for (final extension in extensions) {
        if (filterByProvider && extension.record.id != providerId) {
          continue;
        }
        if (!service.isConfigured(extension.record)) {
          continue;
        }
        final matchingTypes = <MediaType>[
          for (final raw in extension.manifest.media)
            if (MediaType.tryParse(raw) case final MediaType mediaType
                when shouldFetch(mediaType))
              mediaType,
        ];
        if (extension.manifest.media.isNotEmpty && matchingTypes.isEmpty) {
          continue;
        }
        final searchTypes = extension.record.id == 'tmdb'
            ? <MediaType?>[selectedType]
            : (matchingTypes.isNotEmpty
                  ? matchingTypes.cast<MediaType?>()
                  : <MediaType?>[selectedType]);
        for (final targetType in searchTypes) {
          tasks.add(
            _extensionGate.run(() async {
              final result = await _invokeExtensionSafely(
                extension,
                'search',
                <String, Object?>{
                  'query': query,
                  'page': page,
                  'perPage': 24,
                  'allowAdult': allowAdult,
                  if (!allowAdult) 'isAdult': false,
                  if (targetType != null) ...<String, Object?>{
                    'mediaType': targetType.wireValue,
                    'type': targetType.wireValue.toUpperCase(),
                  },
                },
                fallbackMediaType: targetType,
                allowAdult: allowAdult,
                enabledDomains: enabledDomains,
                failedById: failedById,
              );
              if (result.failed) {
                hasUpstreamError = true;
              }
              return result.items;
            }),
          );
        }
      }

      if (shouldFetch(MediaType.manga)) {
        tasks.add(
          _queryFulfillmentKind(
            ServiceInstanceKind.inkarr,
            MediaType.manga,
            providerId: providerId,
            query: query,
            page: page,
            allowAdult: allowAdult,
            onError: () => hasUpstreamError = true,
          ),
        );
      }
      if (shouldFetch(MediaType.audio)) {
        tasks.add(
          _queryFulfillmentKind(
            ServiceInstanceKind.phonarr,
            MediaType.audio,
            providerId: providerId,
            query: query,
            page: page,
            allowAdult: allowAdult,
            onError: () => hasUpstreamError = true,
          ),
        );
      }

      final batches = await Future.wait(tasks);
      final results = <CatalogItem>[for (final batch in batches) ...batch];
      return (
        items: !filterByProvider
            ? results
            : results
                  .where(
                    (item) => item.id.providerId.toLowerCase() == providerId,
                  )
                  .toList(growable: false),
        hasUpstreamError: hasUpstreamError,
        failedProviders: _serializeFailedProviders(failedById),
      );
    }

    final allowTmdb = !filterByProvider || providerId == 'tmdb';
    final allowAnilist = !filterByProvider || providerId == 'anilist';
    final allowFulfillment =
        !filterByProvider || (providerId != 'tmdb' && providerId != 'anilist');

    if (allowTmdb &&
        tmdbClient != null &&
        (shouldFetch(MediaType.movie) || shouldFetch(MediaType.tv))) {
      tasks.add(() async {
        try {
          final tmdbResults = await tmdbClient!.searchMulti(
            query: query,
            page: page,
            allowAdult: allowAdult,
          );
          return <CatalogItem>[
            for (final item in tmdbResults)
              if ((selectedType == null || item.id.mediaType == selectedType) &&
                  enabledDomains.contains(item.id.mediaType))
                item,
          ];
        } on Object catch (error) {
          hasUpstreamError = true;
          failedById.putIfAbsent('tmdb', () => _safeShortError(error));
          _logger.warning(
            'TMDB multi search failed: '
            '${_redactor.redactString(error.toString())}',
          );
          return const <CatalogItem>[];
        }
      }());
    }

    if (allowAnilist && anilistClient != null && config.anilistEnabled) {
      if (shouldFetch(MediaType.anime)) {
        tasks.add(() async {
          try {
            return await anilistClient!.search(
              mediaType: MediaType.anime,
              query: query,
              page: page,
              allowAdult: allowAdult,
            );
          } on Object catch (error) {
            hasUpstreamError = true;
            failedById.putIfAbsent('anilist', () => _safeShortError(error));
            _logger.warning(
              'AniList anime search failed: '
              '${_redactor.redactString(error.toString())}',
            );
            return const <CatalogItem>[];
          }
        }());
      }
      if (shouldFetch(MediaType.manga)) {
        tasks.add(() async {
          try {
            return await anilistClient!.search(
              mediaType: MediaType.manga,
              query: query,
              page: page,
              allowAdult: allowAdult,
            );
          } on Object catch (error) {
            hasUpstreamError = true;
            failedById.putIfAbsent('anilist', () => _safeShortError(error));
            _logger.warning(
              'AniList manga search failed: '
              '${_redactor.redactString(error.toString())}',
            );
            return const <CatalogItem>[];
          }
        }());
      }
    }

    if (allowFulfillment && shouldFetch(MediaType.manga)) {
      tasks.add(
        _queryFulfillmentKind(
          ServiceInstanceKind.inkarr,
          MediaType.manga,
          providerId: providerId,
          query: query,
          page: page,
          allowAdult: allowAdult,
          onError: () => hasUpstreamError = true,
        ),
      );
    }

    if (allowFulfillment && shouldFetch(MediaType.audio)) {
      tasks.add(
        _queryFulfillmentKind(
          ServiceInstanceKind.phonarr,
          MediaType.audio,
          providerId: providerId,
          query: query,
          page: page,
          allowAdult: allowAdult,
          onError: () => hasUpstreamError = true,
        ),
      );
    }

    final batches = await Future.wait(tasks);
    final results = <CatalogItem>[for (final batch in batches) ...batch];

    return (
      items: !filterByProvider
          ? results
          : results
                .where((item) => item.id.providerId.toLowerCase() == providerId)
                .toList(growable: false),
      hasUpstreamError: hasUpstreamError,
      failedProviders: _serializeFailedProviders(failedById),
    );
  }

  Future<
    ({List<CatalogItem> items, List<Map<String, Object?>> failedProviders})
  >
  _fetchBrowseItems({
    MediaType? mediaType,
    String? providerId,
    String? rail,
    String? query,
    required Set<MediaType> enabledDomains,
    required int page,
    required int limit,
    required bool allowAdult,
  }) async {
    if (query != null && query.isNotEmpty && (rail == null || rail.isEmpty)) {
      final fetched = await _fetchSearchItems(
        query: query,
        normalizedType: mediaType?.wireValue ?? 'all',
        providerId: providerId,
        enabledDomains: enabledDomains,
        allowAdult: allowAdult,
        page: page,
      );
      return (items: fetched.items, failedProviders: fetched.failedProviders);
    }

    if (_useExtensionCatalog ||
        (metadataExtensionService != null &&
            providerId != null &&
            providerId != 'tmdb' &&
            providerId != 'anilist')) {
      final service = metadataExtensionService!;
      final failedById = <String, String>{};
      final extensions = await service.listDiscoverableExtensions(
        allowAdult: allowAdult,
        requireShowInDiscover: false,
      );
      if (providerId != null && providerId.isNotEmpty) {
        final match = extensions
            .where((ext) => ext.record.id == providerId)
            .firstOrNull;
        if (match != null) {
          if (!service.isConfigured(match.record)) {
            return const (
              items: <CatalogItem>[],
              failedProviders: <Map<String, Object?>>[],
            );
          }
          if (_isBlockedAdultRail(match, rail, allowAdult: allowAdult)) {
            return const (
              items: <CatalogItem>[],
              failedProviders: <Map<String, Object?>>[],
            );
          }
          if (mediaType != null &&
              match.manifest.media.isNotEmpty &&
              !match.manifest.media.contains(mediaType.wireValue)) {
            return const (
              items: <CatalogItem>[],
              failedProviders: <Map<String, Object?>>[],
            );
          }
          final matchedRail = _findManifestRail(match, rail);
          MediaType? effectiveType = mediaType;
          if (effectiveType == null) {
            final railMediaType = MediaType.tryParse(matchedRail?.mediaType);
            if (railMediaType != null) {
              if (!enabledDomains.contains(railMediaType)) {
                return const (
                  items: <CatalogItem>[],
                  failedProviders: <Map<String, Object?>>[],
                );
              }
              effectiveType = railMediaType;
            } else if (match.manifest.media.isNotEmpty) {
              effectiveType = _firstEnabledManifestMediaType(
                match,
                enabledDomains,
              );
              if (effectiveType == null) {
                return const (
                  items: <CatalogItem>[],
                  failedProviders: <Map<String, Object?>>[],
                );
              }
            }
          }
          final result = await _invokeExtensionSafely(
            match,
            'browse',
            <String, Object?>{
              ...?matchedRail?.params,
              'rail': ?(matchedRail?.id ?? rail),
              if (query != null && query.isNotEmpty) 'query': query,
              'page': page,
              'limit': limit,
              'perPage': limit,
              if (effectiveType != null) ...<String, Object?>{
                'mediaType': effectiveType.wireValue,
                'type': effectiveType.wireValue.toUpperCase(),
              },
              'allowAdult': allowAdult,
              if (!allowAdult) 'isAdult': false,
            },
            fallbackMediaType: effectiveType,
            allowAdult: allowAdult,
            enabledDomains: enabledDomains,
            failedById: failedById,
          );
          return (
            items: result.items,
            failedProviders: _serializeFailedProviders(failedById),
          );
        }
        final fulfillmentItems = await _queryFulfillmentForBrowse(
          mediaType: mediaType,
          providerId: providerId,
          enabledDomains: enabledDomains,
          page: page,
          limit: limit,
          allowAdult: allowAdult,
        );
        return (
          items: fulfillmentItems,
          failedProviders: const <Map<String, Object?>>[],
        );
      }

      if (mediaType != null) {
        final tasks = <Future<List<CatalogItem>>>[];
        for (final extension in extensions) {
          if (!service.isConfigured(extension.record)) {
            continue;
          }
          if (_isBlockedAdultRail(extension, rail, allowAdult: allowAdult)) {
            continue;
          }
          if (extension.manifest.media.isNotEmpty &&
              !extension.manifest.media.contains(mediaType.wireValue)) {
            continue;
          }
          final matchedRail = _findManifestRail(extension, rail);
          tasks.add(
            _extensionGate.run(() async {
              final result = await _invokeExtensionSafely(
                extension,
                'browse',
                <String, Object?>{
                  ...?matchedRail?.params,
                  'rail': ?(matchedRail?.id ?? rail),
                  if (query != null && query.isNotEmpty) 'query': query,
                  'page': page,
                  'limit': limit,
                  'perPage': limit,
                  'mediaType': mediaType.wireValue,
                  'type': mediaType.wireValue.toUpperCase(),
                  'allowAdult': allowAdult,
                  if (!allowAdult) 'isAdult': false,
                },
                fallbackMediaType: mediaType,
                allowAdult: allowAdult,
                enabledDomains: enabledDomains,
                failedById: failedById,
              );
              return result.items;
            }),
          );
        }
        if (mediaType == MediaType.manga || mediaType == MediaType.audio) {
          tasks.add(
            _queryFulfillmentKind(
              mediaType == MediaType.audio
                  ? ServiceInstanceKind.phonarr
                  : ServiceInstanceKind.inkarr,
              mediaType,
              page: page,
              limit: limit,
              allowAdult: allowAdult,
            ),
          );
        }
        final batches = await Future.wait(tasks);
        return (
          items: <CatalogItem>[for (final batch in batches) ...batch],
          failedProviders: _serializeFailedProviders(failedById),
        );
      }
      return const (
        items: <CatalogItem>[],
        failedProviders: <Map<String, Object?>>[],
      );
    }

    if (providerId == 'tmdb') {
      if (tmdbClient == null) {
        return const (
          items: <CatalogItem>[],
          failedProviders: <Map<String, Object?>>[],
        );
      }
      if (mediaType == MediaType.tv) {
        return (
          items: enabledDomains.contains(MediaType.tv)
              ? await tmdbClient!.discoverTv(page: page, allowAdult: allowAdult)
              : const <CatalogItem>[],
          failedProviders: const <Map<String, Object?>>[],
        );
      }
      if (mediaType == MediaType.movie) {
        return (
          items: enabledDomains.contains(MediaType.movie)
              ? await tmdbClient!.discoverMovies(
                  page: page,
                  allowAdult: allowAdult,
                )
              : const <CatalogItem>[],
          failedProviders: const <Map<String, Object?>>[],
        );
      }
      if (mediaType == null) {
        if (enabledDomains.contains(MediaType.movie)) {
          return (
            items: await tmdbClient!.discoverMovies(
              page: page,
              allowAdult: allowAdult,
            ),
            failedProviders: const <Map<String, Object?>>[],
          );
        }
        if (enabledDomains.contains(MediaType.tv)) {
          return (
            items: await tmdbClient!.discoverTv(
              page: page,
              allowAdult: allowAdult,
            ),
            failedProviders: const <Map<String, Object?>>[],
          );
        }
      }
      return const (
        items: <CatalogItem>[],
        failedProviders: <Map<String, Object?>>[],
      );
    }
    if (providerId == 'anilist') {
      if (anilistClient == null || !config.anilistEnabled) {
        return const (
          items: <CatalogItem>[],
          failedProviders: <Map<String, Object?>>[],
        );
      }
      if (mediaType == MediaType.anime || mediaType == MediaType.manga) {
        return (
          items: enabledDomains.contains(mediaType)
              ? await anilistClient!.discover(
                  mediaType: mediaType!,
                  page: page,
                  perPage: limit,
                  allowAdult: allowAdult,
                )
              : const <CatalogItem>[],
          failedProviders: const <Map<String, Object?>>[],
        );
      }
      if (mediaType == null) {
        final targetType = enabledDomains.contains(MediaType.anime)
            ? MediaType.anime
            : (enabledDomains.contains(MediaType.manga)
                  ? MediaType.manga
                  : null);
        if (targetType == null) {
          return const (
            items: <CatalogItem>[],
            failedProviders: <Map<String, Object?>>[],
          );
        }
        return (
          items: await anilistClient!.discover(
            mediaType: targetType,
            page: page,
            perPage: limit,
            allowAdult: allowAdult,
          ),
          failedProviders: const <Map<String, Object?>>[],
        );
      }
      return const (
        items: <CatalogItem>[],
        failedProviders: <Map<String, Object?>>[],
      );
    }
    if (providerId != null && providerId.isNotEmpty) {
      return (
        items: await _queryFulfillmentForBrowse(
          mediaType: mediaType,
          providerId: providerId,
          enabledDomains: enabledDomains,
          page: page,
          limit: limit,
          allowAdult: allowAdult,
        ),
        failedProviders: const <Map<String, Object?>>[],
      );
    }
    if (mediaType == MediaType.movie &&
        tmdbClient != null &&
        enabledDomains.contains(MediaType.movie)) {
      return (
        items: await tmdbClient!.discoverMovies(
          page: page,
          allowAdult: allowAdult,
        ),
        failedProviders: const <Map<String, Object?>>[],
      );
    }
    if (mediaType == MediaType.tv &&
        tmdbClient != null &&
        enabledDomains.contains(MediaType.tv)) {
      return (
        items: await tmdbClient!.discoverTv(page: page, allowAdult: allowAdult),
        failedProviders: const <Map<String, Object?>>[],
      );
    }
    if (mediaType == MediaType.anime &&
        anilistClient != null &&
        config.anilistEnabled &&
        enabledDomains.contains(MediaType.anime)) {
      return (
        items: await anilistClient!.discover(
          mediaType: MediaType.anime,
          page: page,
          perPage: limit,
          allowAdult: allowAdult,
        ),
        failedProviders: const <Map<String, Object?>>[],
      );
    }
    if (mediaType == MediaType.audio &&
        enabledDomains.contains(MediaType.audio)) {
      return (
        items: await _queryFulfillmentKind(
          ServiceInstanceKind.phonarr,
          MediaType.audio,
          page: page,
          limit: limit,
          allowAdult: allowAdult,
        ),
        failedProviders: const <Map<String, Object?>>[],
      );
    }
    if (mediaType == MediaType.manga &&
        enabledDomains.contains(MediaType.manga)) {
      return (
        items: await _queryFulfillmentKind(
          ServiceInstanceKind.inkarr,
          MediaType.manga,
          page: page,
          limit: limit,
          allowAdult: allowAdult,
        ),
        failedProviders: const <Map<String, Object?>>[],
      );
    }
    return const (
      items: <CatalogItem>[],
      failedProviders: <Map<String, Object?>>[],
    );
  }

  Future<List<CatalogItem>> _queryFulfillmentForBrowse({
    MediaType? mediaType,
    required String providerId,
    required Set<MediaType> enabledDomains,
    required int page,
    required int limit,
    required bool allowAdult,
  }) async {
    if (mediaType == MediaType.audio) {
      return enabledDomains.contains(MediaType.audio)
          ? _queryFulfillmentKind(
              ServiceInstanceKind.phonarr,
              MediaType.audio,
              providerId: providerId,
              page: page,
              limit: limit,
              allowAdult: allowAdult,
            )
          : const <CatalogItem>[];
    }
    if (mediaType == MediaType.manga) {
      return enabledDomains.contains(MediaType.manga)
          ? _queryFulfillmentKind(
              ServiceInstanceKind.inkarr,
              MediaType.manga,
              providerId: providerId,
              page: page,
              limit: limit,
              allowAdult: allowAdult,
            )
          : const <CatalogItem>[];
    }
    if (mediaType == null) {
      final tasks = <Future<List<CatalogItem>>>[
        if (enabledDomains.contains(MediaType.manga))
          _queryFulfillmentKind(
            ServiceInstanceKind.inkarr,
            MediaType.manga,
            providerId: providerId,
            page: page,
            limit: limit,
            allowAdult: allowAdult,
          ),
        if (enabledDomains.contains(MediaType.audio))
          _queryFulfillmentKind(
            ServiceInstanceKind.phonarr,
            MediaType.audio,
            providerId: providerId,
            page: page,
            limit: limit,
            allowAdult: allowAdult,
          ),
      ];
      final batches = await Future.wait(tasks);
      return <CatalogItem>[for (final batch in batches) ...batch];
    }
    return const <CatalogItem>[];
  }

  Future<({List<CatalogItem> items, bool failed})> _invokeExtensionSafely(
    DiscoverableExtension extension,
    String operation,
    Map<String, Object?> input, {
    MediaType? fallbackMediaType,
    required bool allowAdult,
    required Set<MediaType> enabledDomains,
    required Map<String, String> failedById,
  }) async {
    final service = metadataExtensionService!;
    MetadataExtensionHost? host;
    try {
      try {
        host = await service.getHost(extension.record.id);
      } on ForbiddenError catch (error) {
        final safeMessage = _safeShortError(error);
        failedById.putIfAbsent(extension.record.id, () => safeMessage);
        _logger.warning(
          'Metadata extension "${extension.record.id}" unavailable during $operation: '
          '$safeMessage',
        );
        return (items: const <CatalogItem>[], failed: true);
      } on NotFoundError catch (error) {
        final safeMessage = _safeShortError(error);
        failedById.putIfAbsent(extension.record.id, () => safeMessage);
        _logger.warning(
          'Metadata extension "${extension.record.id}" unavailable during $operation: '
          '$safeMessage',
        );
        return (items: const <CatalogItem>[], failed: true);
      }
      final result = await host
          .invoke(operation, input)
          .timeout(extensionTimeout);
      if (extension.record.lastError != null) {
        service.recordExtensionError(
          extension.record.id,
          null,
          expectedSha256: extension.record.expectedSha256,
          matchApprovedSha256: true,
          approvedSha256: extension.record.approvedSha256,
        );
      }
      final items = _parseExtensionCatalogItems(
        result,
        extension: extension,
        fallbackMediaType: fallbackMediaType,
        allowAdult: allowAdult,
        enabledDomains: enabledDomains,
      );
      return (items: items, failed: false);
    } on TimeoutException {
      const message = 'Timed out.';
      failedById.putIfAbsent(extension.record.id, () => message);
      service.recordExtensionError(
        extension.record.id,
        message,
        expectedSha256: extension.record.expectedSha256,
        matchApprovedSha256: true,
        approvedSha256: extension.record.approvedSha256,
      );
      _logger.warning(
        'Metadata extension "${extension.record.id}" timed out during $operation.',
      );
      return (items: const <CatalogItem>[], failed: true);
    } on Object catch (error) {
      final safeMessage = _safeShortError(error);
      failedById.putIfAbsent(extension.record.id, () => safeMessage);
      service.recordExtensionError(
        extension.record.id,
        safeMessage,
        expectedSha256: extension.record.expectedSha256,
        matchApprovedSha256: true,
        approvedSha256: extension.record.approvedSha256,
      );
      _logger.warning(
        'Metadata extension "${extension.record.id}" failed during $operation: '
        '$safeMessage',
      );
      return (items: const <CatalogItem>[], failed: true);
    } finally {
      host?.close();
    }
  }

  Future<CatalogDetail?> _fetchExtensionDetail({
    required CanonicalMediaId mediaId,
    required bool allowAdult,
  }) async {
    final service = metadataExtensionService;
    if (service == null) {
      return null;
    }
    final extensions = await service.listDiscoverableExtensions(
      allowAdult: allowAdult,
      requireShowInDiscover: false,
    );
    final extension = extensions
        .where((ext) => ext.record.id == mediaId.providerId)
        .firstOrNull;
    if (extension == null || !service.isConfigured(extension.record)) {
      return null;
    }
    if (extension.manifest.media.isNotEmpty &&
        !extension.manifest.media.contains(mediaId.mediaType.wireValue)) {
      return null;
    }
    final host = await service.getHost(extension.record.id);
    try {
      final raw = await host
          .invoke('detail', <String, Object?>{
            'id': mediaId.externalId,
            'mediaType': mediaId.mediaType.wireValue,
            'type': mediaId.mediaType.wireValue.toUpperCase(),
            'allowAdult': allowAdult,
            if (!allowAdult) 'isAdult': false,
          })
          .timeout(extensionTimeout);
      final rawItems = raw['items'];
      if (rawItems is! List || rawItems.isEmpty) {
        return null;
      }
      final first = rawItems.first;
      if (first is! Map) {
        return null;
      }
      final normalized = _normalizeExtensionItemMap(
        Map<String, Object?>.from(first),
        extension: extension,
        fallbackMediaType: mediaId.mediaType,
      );
      normalized['externalId'] = mediaId.externalId;
      normalized['mediaType'] = mediaId.mediaType.wireValue;
      normalized['providerId'] = extension.record.id;
      final detail = CatalogDetail.fromJson(normalized);
      if (extension.record.lastError != null) {
        service.recordExtensionError(
          extension.record.id,
          null,
          expectedSha256: extension.record.expectedSha256,
          matchApprovedSha256: true,
          approvedSha256: extension.record.approvedSha256,
        );
      }
      return detail;
    } on TimeoutException {
      service.recordExtensionError(
        extension.record.id,
        'Timed out.',
        expectedSha256: extension.record.expectedSha256,
        matchApprovedSha256: true,
        approvedSha256: extension.record.approvedSha256,
      );
      throw UpstreamError('Provider "${extension.record.id}" timed out.');
    } finally {
      host.close();
    }
  }

  List<CatalogItem> _parseExtensionCatalogItems(
    Map<String, Object?> result, {
    required DiscoverableExtension extension,
    MediaType? fallbackMediaType,
    required bool allowAdult,
    required Set<MediaType> enabledDomains,
  }) {
    final rawItems = result['items'];
    if (rawItems is! List) {
      return const <CatalogItem>[];
    }
    final items = <CatalogItem>[];
    for (final rawEntry in rawItems) {
      if (rawEntry is! Map) {
        continue;
      }
      try {
        final normalized = _normalizeExtensionItemMap(
          Map<String, Object?>.from(rawEntry),
          extension: extension,
          fallbackMediaType: fallbackMediaType,
        );
        final item = CatalogItem.fromJson(normalized);
        if (!enabledDomains.contains(item.id.mediaType)) {
          continue;
        }
        if (item.isAdult && !allowAdult) {
          continue;
        }
        items.add(item);
      } on FormatException {
        continue;
      }
    }
    return items;
  }

  Map<String, Object?> _normalizeExtensionItemMap(
    Map<String, Object?> raw, {
    required DiscoverableExtension extension,
    MediaType? fallbackMediaType,
  }) {
    final normalized = Map<String, Object?>.from(raw);
    normalized['providerId'] = extension.record.id;
    final rawMediaType = normalized['mediaType'];
    if (rawMediaType is! String || MediaType.tryParse(rawMediaType) == null) {
      final fallback =
          fallbackMediaType ??
          (extension.manifest.media.isNotEmpty
              ? MediaType.tryParse(extension.manifest.media.first)
              : null);
      if (fallback != null) {
        normalized['mediaType'] = fallback.wireValue;
      }
    }
    final rawExternalId = normalized['externalId'];
    if (rawExternalId is num) {
      normalized['externalId'] = '$rawExternalId';
    }
    if (extension.record.contentRating == 'adult') {
      normalized['isAdult'] = true;
      normalized['contentRating'] = 'adult';
    }
    return normalized;
  }

  List<Map<String, Object?>> _serializeFailedProviders(
    Map<String, String> failedById,
  ) => <Map<String, Object?>>[
    for (final entry in failedById.entries)
      <String, Object?>{'id': entry.key, 'message': entry.value},
  ];

  String _safeShortError(Object error) {
    final raw = error is DomainError ? error.message : error.toString();
    final redacted = _redactor
        .redactString(raw)
        .replaceAll(RegExp(r'\s+'), ' ');
    final trimmed = redacted.trim();
    if (trimmed.length <= 160) {
      return trimmed;
    }
    return '${trimmed.substring(0, 157)}...';
  }

  Future<List<CatalogItem>> _queryFulfillmentKind(
    ServiceInstanceKind kind,
    MediaType mediaType, {
    String? providerId,
    String? query,
    int page = 1,
    int limit = 24,
    required bool allowAdult,
    void Function()? onError,
  }) async {
    final eligible = database
        .listInstances(kind: kind, enabled: true)
        .where((instance) => !instance.isAdult || allowAdult);
    final batches = await Future.wait(
      eligible.map((instance) async {
        final client = integrationService.createFulfillmentClient(instance);
        try {
          final items = query != null && query.isNotEmpty
              ? await client.searchCatalog(
                  query: query,
                  providerId: providerId,
                  page: page,
                )
              : await client.browseCatalog(
                  providerId: providerId,
                  page: page,
                  limit: limit,
                );
          final libraryCache = <CanonicalMediaId, LibraryItemRecord?>{};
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
                _isLocallyAdult(canonicalId, libraryCache: libraryCache);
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
        } on Object catch (error) {
          onError?.call();
          _logger.warning(
            'Fulfillment catalog query failed on instance=${instance.id}: '
            '${_redactor.redactString(error.toString())}',
          );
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
    required Map<CanonicalMediaId, LibraryItemRecord?> libraryCache,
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
            _isLocallyAdult(mediaId, libraryCache: libraryCache);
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
      } on Object catch (error) {
        _logger.fine(
          'Fulfillment detail lookup failed on instance=${instance.id}: '
          '${_redactor.redactString(error.toString())}',
        );
        continue;
      } finally {
        client.close();
      }
    }
    return null;
  }

  LibraryItemRecord? _lookupLibraryItem(
    CanonicalMediaId mediaId,
    Map<CanonicalMediaId, LibraryItemRecord?> libraryCache,
  ) {
    if (libraryCache.containsKey(mediaId)) {
      return libraryCache[mediaId];
    }
    final record = database.getLibraryItem(mediaId);
    libraryCache[mediaId] = record;
    return record;
  }

  bool _isItemAdult(
    CatalogItem item, {
    required Map<CanonicalMediaId, LibraryItemRecord?> libraryCache,
  }) => item.isAdult || _isLocallyAdult(item.id, libraryCache: libraryCache);

  bool _isLocallyAdult(
    CanonicalMediaId mediaId, {
    Map<CanonicalMediaId, LibraryItemRecord?>? libraryCache,
  }) {
    final libraryItem = libraryCache != null
        ? _lookupLibraryItem(mediaId, libraryCache)
        : database.getLibraryItem(mediaId);
    return (libraryItem?.isAdult ?? false) ||
        database.hasAdultRequestForMedia(mediaId) ||
        coverStore.isMediaAdult(mediaId);
  }

  Map<String, Object?> _serializeCatalogItem(
    CatalogItem item, {
    required bool effectiveAdult,
    bool? isAdultOverride,
    required Map<CanonicalMediaId, LibraryItemRecord?> libraryCache,
  }) {
    final effectiveItemIsAdult =
        isAdultOverride ?? _isItemAdult(item, libraryCache: libraryCache);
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
    final libraryItem = _lookupLibraryItem(item.id, libraryCache);
    final availability = _resolveAvailability(
      item.id,
      libraryItem: libraryItem,
      effectiveAdult: effectiveAdult,
    );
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
    required LibraryItemRecord? libraryItem,
    required bool effectiveAdult,
  }) {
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

  static bool _railMatchesDiscoverFilter(
    DiscoverableExtension extension, {
    required MediaType? railMediaType,
    required MediaType? requestedType,
    required Set<MediaType> enabledDomains,
  }) {
    if (requestedType != null) {
      if (railMediaType != null) {
        return railMediaType == requestedType;
      }
      return extension.manifest.media.isEmpty ||
          extension.manifest.media.contains(requestedType.wireValue);
    }
    if (railMediaType != null) {
      return enabledDomains.contains(railMediaType);
    }
    return extension.manifest.media.isEmpty ||
        _firstEnabledManifestMediaType(extension, enabledDomains) != null;
  }

  static MediaType? _firstEnabledManifestMediaType(
    DiscoverableExtension extension,
    Set<MediaType> enabledDomains,
  ) {
    for (final candidate in extension.manifest.media) {
      final parsed = MediaType.tryParse(candidate);
      if (parsed != null && enabledDomains.contains(parsed)) {
        return parsed;
      }
    }
    return null;
  }

  static MetadataRailDefinition? _findManifestRail(
    DiscoverableExtension extension,
    String? rail,
  ) {
    if (rail == null || rail.isEmpty) {
      return null;
    }
    final lowerRail = rail.toLowerCase();
    final prefix = '${extension.record.id.toLowerCase()}:';
    final normalizedRail = lowerRail.startsWith(prefix)
        ? lowerRail.substring(prefix.length)
        : lowerRail;
    for (final candidate in extension.manifest.rails) {
      final candidateId = candidate.id.toLowerCase();
      if (candidateId == lowerRail || candidateId == normalizedRail) {
        return candidate;
      }
    }
    return null;
  }

  static bool _isBlockedAdultRail(
    DiscoverableExtension extension,
    String? rail, {
    required bool allowAdult,
  }) => !allowAdult && _findManifestRail(extension, rail)?.adultOnly == true;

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
