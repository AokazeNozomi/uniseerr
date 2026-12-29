import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/jellyfin_client.dart';
import '../clients/komga_client.dart';
import '../clients/shoko_client.dart';
import '../domain/adult_policy.dart';
import '../domain/media_identity.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'cover_store.dart';
import 'portal_serializers.dart';

/// Read-only ownership sync across connected Media Server instances (`jellyfin`,
/// `komga`, `shoko`), strictly filtered by [AdultPolicy] on reads.
class LibrarySyncService {
  static const int _maxSyncPages = 200;

  LibrarySyncService({
    required this.database,
    required this.coverStore,
    this.httpClient,
    SecretRedactor? redactor,
    Logger? logger,
    DateTime Function()? clock,
  }) : redactor = redactor ?? SecretRedactor(),
       _logger = logger ?? Logger('uniseerr.library_sync'),
       _clock = clock ?? DateTime.now;

  final UniseerrDatabase database;
  final CoverStore coverStore;
  final http.Client? httpClient;
  final SecretRedactor redactor;
  final Logger _logger;
  final DateTime Function() _clock;
  Future<Map<String, Object?>>? _inFlightSync;

  static const int defaultLibraryPageLimit = 100;
  static const int maxLibraryPageLimit = 200;

  /// Lists a paginated slice of synced library items filtered strictly by
  /// [AdultPolicy], optional search [query], and allowlisted [sort].
  Map<String, Object?> listLibrary({
    required bool serverAllowAdult,
    required bool userAllowAdult,
    MediaType? mediaType,
    String? instanceId,
    String? query,
    String sort = 'recent',
    int limit = defaultLibraryPageLimit,
    int offset = 0,
  }) {
    if (limit < 1 || limit > maxLibraryPageLimit) {
      throw const ValidationError(
        'Query parameter "limit" must be an integer between 1 and $maxLibraryPageLimit.',
      );
    }
    if (offset < 0) {
      throw const ValidationError(
        'Query parameter "offset" must be a non-negative integer.',
      );
    }
    final normalizedSort = sort.trim().toLowerCase().isEmpty
        ? 'recent'
        : sort.trim().toLowerCase();
    final allowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    );
    while (true) {
      final total = database.library.countLibraryItems(
        allowAdult: allowAdult,
        mediaType: mediaType,
        instanceId: instanceId,
        query: query,
      );
      final items = database.library.listLibraryItems(
        allowAdult: allowAdult,
        mediaType: mediaType,
        instanceId: instanceId,
        query: query,
        sort: normalizedSort,
        limit: limit,
        offset: offset,
      );
      final mediaIds = items.map((item) => item.id).toList(growable: false);
      final adultRequestIds = allowAdult
          ? database.requests.findAdultRequestMediaIds(mediaIds)
          : const <CanonicalMediaId>{};
      final instancesById = database.instances.getInstancesByIds(<String>{
        ...items
            .map((item) => item.instanceId)
            .whereType<String>()
            .where((id) => id.isNotEmpty),
        ...coverStore.instanceIdsForMediaIds(mediaIds),
      });
      final visible = <Map<String, Object?>>[];
      var ratchetedAny = false;
      for (final item in items) {
        final effectiveIsAdult =
            item.isAdult ||
            adultRequestIds.contains(item.id) ||
            coverStore.isMediaAdult(item.id, instancesById: instancesById);
        if (effectiveIsAdult && !item.isAdult) {
          database.library.ratchetLibraryItemAdult(item.id, now: _clock());
          coverStore.ratchetCanonicalMediaAdult(item.id);
          ratchetedAny = true;
        }
        if (!AdultPolicy.canView(
          isAdult: effectiveIsAdult,
          serverAllowAdult: serverAllowAdult,
          userAllowAdult: userAllowAdult,
        )) {
          continue;
        }
        final instance = item.instanceId != null
            ? instancesById[item.instanceId!]
            : null;
        final serialized = PortalSerializers.libraryItem(
          item,
          sourceInstanceName: instance?.name,
        );
        serialized['isAdult'] = effectiveIsAdult;
        visible.add(serialized);
      }
      if (!allowAdult && ratchetedAny) {
        continue;
      }
      return <String, Object?>{
        'items': visible,
        'total': total,
        'limit': limit,
        'offset': offset,
        'hasMore': (offset + items.length) < total,
      };
    }
  }

  /// Synchronizes ownership records over APIs from enabled Media Server
  /// instances (`jellyfin`, `komga`, `shoko`). All `*arr` instances (`radarr`,
  /// `sonarr`, `whisparr`, `scryer`, `inkarr`, `phonarr`) are skipped.
  /// Concurrent calls share the active in-flight sync.
  Future<Map<String, Object?>> syncAll() {
    final existing = _inFlightSync;
    if (existing != null) {
      return existing;
    }
    final future = _runSyncAll();
    _inFlightSync = future;
    return future.whenComplete(() {
      if (identical(_inFlightSync, future)) {
        _inFlightSync = null;
      }
    });
  }

  Future<Map<String, Object?>> _runSyncAll() async {
    final enabledInstances = database.instances
        .listInstances(enabled: true)
        .where(_isMediaServerKind)
        .toList(growable: false);
    final instanceResults = await Future.wait(
      enabledInstances.map((instance) async {
        try {
          final count = await _syncInstance(instance);
          return <String, Object?>{
            'instanceId': instance.id,
            'instanceName': instance.name,
            'kind': instance.kind.wireValue,
            'ok': true,
            'synced': count,
          };
        } on Object catch (error) {
          return <String, Object?>{
            'instanceId': instance.id,
            'instanceName': instance.name,
            'kind': instance.kind.wireValue,
            'ok': false,
            'synced': 0,
            'message': redactor.redactString(error.toString()),
          };
        }
      }),
    );
    var totalSynced = 0;
    for (final result in instanceResults) {
      totalSynced += result['synced'] as int? ?? 0;
    }
    return <String, Object?>{
      'synced': totalSynced,
      'instances': instanceResults,
    };
  }

  static bool _isMediaServerKind(ServiceInstanceRecord instance) =>
      instance.kind == ServiceInstanceKind.jellyfin ||
      instance.kind == ServiceInstanceKind.komga ||
      instance.kind == ServiceInstanceKind.shoko;

  Future<int> _syncInstance(ServiceInstanceRecord instance) {
    final apiKey = instance.apiKey ?? '';
    return switch (instance.kind) {
      ServiceInstanceKind.jellyfin => _syncJellyfin(instance, apiKey),
      ServiceInstanceKind.komga => _syncKomga(instance, apiKey),
      ServiceInstanceKind.shoko => _syncShoko(instance, apiKey),
      _ => throw StateError(
        'Library sync supports only Media Server instances, got ${instance.kind.wireValue}.',
      ),
    };
  }

  /// Fetches paginated batches sequentially and applies [onItem] until a page
  /// returns fewer than [pageSize] items or [_maxSyncPages] is reached.
  Future<int> collectPaginatedItems<T>({
    required int pageSize,
    int startPage = 0,
    required Future<List<T>> Function(int page, int pageSize) fetchPage,
    required bool Function(T item) onItem,
  }) async {
    var synced = 0;
    for (var offset = 0; offset < _maxSyncPages; offset += 1) {
      final page = startPage + offset;
      final items = await fetchPage(page, pageSize);
      for (final item in items) {
        if (onItem(item)) {
          synced += 1;
        }
      }
      if (items.length < pageSize) {
        break;
      }
    }
    return synced;
  }

  Future<int> _syncJellyfin(
    ServiceInstanceRecord instance,
    String apiKey,
  ) async {
    final client = JellyfinClient(
      baseUrl: instance.baseUrl,
      apiKey: apiKey,
      publicUrl: instance.publicUrl,
      httpClient: httpClient,
      redactor: redactor,
    );
    try {
      final mediaItems = <JellyfinItem>[];
      final seasonsByParentId = <String, Set<int>>{};
      await collectPaginatedItems<JellyfinItem>(
        pageSize: 500,
        fetchPage: (page, size) =>
            client.listItems(startIndex: page * size, limit: size),
        onItem: (item) {
          if (item.type.toLowerCase() == 'season') {
            final parentId = normalizeOptionalText(item.parentId);
            final seasonNumber = item.indexNumber;
            if (parentId != null && seasonNumber != null && seasonNumber > 0) {
              seasonsByParentId
                  .putIfAbsent(parentId, () => <int>{})
                  .add(seasonNumber);
            }
            return false;
          }
          mediaItems.add(item);
          return true;
        },
      );
      var synced = 0;
      for (final item in mediaItems) {
        final isMovie = item.type.toLowerCase() == 'movie';
        final mediaType = isMovie ? MediaType.movie : MediaType.tv;
        final tmdbId = normalizeOptionalText(item.providerIds['tmdb']);
        final tvdbId = normalizeOptionalText(item.providerIds['tvdb']);
        final providerId = tmdbId != null
            ? 'tmdb'
            : (tvdbId != null ? 'tvdb' : 'jellyfin');
        final externalId = tmdbId ?? tvdbId ?? item.id;
        final mediaId = CanonicalMediaId(
          mediaType: mediaType,
          providerId: providerId,
          externalId: externalId,
        );
        Map<String, Object?> capabilitiesState = const <String, Object?>{};
        if (!isMovie) {
          final seasonSet = seasonsByParentId[item.id];
          if (seasonSet != null && seasonSet.isNotEmpty) {
            final sortedSeasons = seasonSet.toList()..sort();
            final existing = database.library.getLibraryItem(mediaId);
            capabilitiesState = <String, Object?>{
              if (existing != null) ...existing.capabilitiesState,
              'availableSeasons': sortedSeasons,
            };
          }
        }
        if (_tryUpsertSyncedItem(
          id: mediaId,
          canonicalIds: item.providerIds,
          title: item.name,
          isAdult: instance.isAdult,
          instanceId: instance.id,
          playbackUrl: item.playbackUrl,
          capabilitiesState: capabilitiesState,
        )) {
          synced += 1;
        }
      }
      return synced;
    } finally {
      client.close();
    }
  }

  Future<int> _syncKomga(ServiceInstanceRecord instance, String apiKey) async {
    final client = KomgaClient(
      baseUrl: instance.baseUrl,
      apiKey: apiKey,
      publicUrl: instance.publicUrl,
      httpClient: httpClient,
      redactor: redactor,
    );
    try {
      return await collectPaginatedItems<KomgaSeries>(
        pageSize: 200,
        fetchPage: (page, size) => client.listSeries(page: page, size: size),
        onItem: (series) {
          final hasAdultTag = series.tags.any(AdultPolicy.isAdultRating);
          return _tryUpsertSyncedItem(
            id: CanonicalMediaId(
              mediaType: MediaType.manga,
              providerId: 'komga',
              externalId: series.id,
            ),
            canonicalIds: series.links,
            title: series.name,
            isAdult: instance.isAdult || hasAdultTag,
            instanceId: instance.id,
            playbackUrl: series.playbackUrl,
          );
        },
      );
    } finally {
      client.close();
    }
  }

  Future<int> _syncShoko(ServiceInstanceRecord instance, String apiKey) async {
    final client = ShokoClient(
      baseUrl: instance.baseUrl,
      apiKey: apiKey,
      publicUrl: instance.publicUrl,
      httpClient: httpClient,
      redactor: redactor,
    );
    try {
      return await collectPaginatedItems<ShokoSeries>(
        pageSize: 100,
        startPage: 1,
        fetchPage: (page, size) =>
            client.listSeries(page: page, pageSize: size),
        onItem: (series) {
          final providerId = series.anidbId != null ? 'anidb' : 'shoko';
          final externalId = series.anidbId != null
              ? '${series.anidbId}'
              : '${series.id}';
          return _tryUpsertSyncedItem(
            id: CanonicalMediaId(
              mediaType: MediaType.anime,
              providerId: providerId,
              externalId: externalId,
            ),
            canonicalIds: <String, String>{
              if (series.anidbId != null) 'anidb': '${series.anidbId}',
              if (series.tvdbIds.isNotEmpty) 'tvdb': '${series.tvdbIds.first}',
            },
            title: series.name,
            isAdult: instance.isAdult,
            instanceId: instance.id,
            playbackUrl: series.playbackUrl,
          );
        },
      );
    } finally {
      client.close();
    }
  }

  bool _tryUpsertSyncedItem({
    required CanonicalMediaId id,
    Map<String, String> canonicalIds = const <String, String>{},
    required String title,
    String? subtitle,
    required bool isAdult,
    String? instanceId,
    String? playbackUrl,
    String? coverRef,
    Map<String, Object?> capabilitiesState = const <String, Object?>{},
  }) {
    if (title.trim().isEmpty ||
        id.providerId.trim().isEmpty ||
        id.externalId.trim().isEmpty) {
      _logger.warning(
        'Skipping malformed library item from instance=${instanceId ?? 'unknown'} '
        '(provider="${id.providerId}", externalId="${id.externalId}", '
        'emptyTitle=${title.trim().isEmpty}).',
      );
      return false;
    }
    _upsertSyncedItem(
      id: CanonicalMediaId(
        mediaType: id.mediaType,
        providerId: id.providerId.trim().toLowerCase(),
        externalId: id.externalId.trim(),
      ),
      canonicalIds: canonicalIds,
      title: title,
      subtitle: subtitle,
      isAdult: isAdult,
      instanceId: instanceId,
      playbackUrl: playbackUrl,
      coverRef: coverRef,
      capabilitiesState: capabilitiesState,
    );
    return true;
  }

  void _upsertSyncedItem({
    required CanonicalMediaId id,
    Map<String, String> canonicalIds = const <String, String>{},
    required String title,
    String? subtitle,
    required bool isAdult,
    String? instanceId,
    String? playbackUrl,
    String? coverRef,
    Map<String, Object?> capabilitiesState = const <String, Object?>{},
  }) {
    final effectiveIsAdult = isAdult || coverStore.isCanonicalMediaAdult(id);
    database.library.upsertLibraryItem(
      id: id,
      canonicalIds: canonicalIds,
      title: title,
      subtitle: subtitle,
      isAdult: effectiveIsAdult,
      instanceId: instanceId,
      playbackUrl: playbackUrl,
      coverRef: coverRef,
      capabilitiesState: capabilitiesState,
      updatedAt: _clock(),
    );
    if (effectiveIsAdult) {
      coverStore.ratchetCanonicalMediaAdult(id);
    }
  }
}
