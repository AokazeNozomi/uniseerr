import '../domain/adult_policy.dart';
import '../domain/media_identity.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'blocklist_service.dart';
import 'cover_store.dart';
import 'portal_serializers.dart';

/// Pre-loaded SQLite snapshot covering all local state required to filter,
/// classify, and serialize an entire page of [CatalogItem]s in O(1) queries.
final class CatalogEnrichmentSnapshot {
  const CatalogEnrichmentSnapshot({
    required this.libraryById,
    required this.adultRequestIds,
    required this.activeRequestById,
    required this.blocklistedIds,
    required this.instancesById,
  });

  final Map<CanonicalMediaId, LibraryItemRecord> libraryById;
  final Set<CanonicalMediaId> adultRequestIds;
  final Map<CanonicalMediaId, MediaRequestRecord> activeRequestById;
  final Set<CanonicalMediaId> blocklistedIds;
  final Map<String, ServiceInstanceRecord> instancesById;
}

/// Batches SQLite ownership, request, blocklist, adult-flag, and instance
/// lookups for catalog result pages to eliminate N+1 query storms and avoid
/// unsolicited disk/DB writes on already-consistent read requests.
final class CatalogEnricher {
  const CatalogEnricher({
    required this.database,
    required this.coverStore,
    this.blocklistService,
  });

  final UniseerrDatabase database;
  final CoverStore coverStore;
  final BlocklistService? blocklistService;

  /// Loads all SQLite metadata needed for [items] in bounded batched queries.
  CatalogEnrichmentSnapshot loadSnapshot(
    Iterable<CanonicalMediaId> mediaIds, {
    required bool effectiveAdult,
  }) {
    final ids = mediaIds.toSet();
    if (ids.isEmpty) {
      return const CatalogEnrichmentSnapshot(
        libraryById: <CanonicalMediaId, LibraryItemRecord>{},
        adultRequestIds: <CanonicalMediaId>{},
        activeRequestById: <CanonicalMediaId, MediaRequestRecord>{},
        blocklistedIds: <CanonicalMediaId>{},
        instancesById: <String, ServiceInstanceRecord>{},
      );
    }
    final libraryById = database.library.getLibraryItemsByIds(ids);
    final adultRequestIds = database.requests.findAdultRequestMediaIds(ids);
    final activeRequestById = database.requests.findActiveRequestsByMediaIds(
      ids,
      allowAdult: effectiveAdult,
    );
    final blocklistedIds = blocklistService != null
        ? blocklistService!.findBlocklistedMediaIds(ids)
        : const <CanonicalMediaId>{};
    final instanceIds = <String>{
      ...libraryById.values
          .map((item) => item.instanceId)
          .whereType<String>()
          .where((id) => id.isNotEmpty),
      ...coverStore.instanceIdsForMediaIds(ids),
    };
    final instancesById = database.instances.getInstancesByIds(instanceIds);
    return CatalogEnrichmentSnapshot(
      libraryById: libraryById,
      adultRequestIds: adultRequestIds,
      activeRequestById: activeRequestById,
      blocklistedIds: blocklistedIds,
      instancesById: instancesById,
    );
  }

  /// Resolves whether [item] is adult using a pre-loaded [snapshot].
  bool isItemAdult(
    CatalogItem item, {
    required CatalogEnrichmentSnapshot snapshot,
  }) => item.isAdult || isLocallyAdultFromSnapshot(item.id, snapshot: snapshot);

  /// Resolves local adult classification using a pre-loaded [snapshot] with
  /// zero additional SQLite queries.
  bool isLocallyAdultFromSnapshot(
    CanonicalMediaId mediaId, {
    required CatalogEnrichmentSnapshot snapshot,
  }) =>
      (snapshot.libraryById[mediaId]?.isAdult ?? false) ||
      snapshot.adultRequestIds.contains(mediaId) ||
      coverStore.isMediaAdult(mediaId, instancesById: snapshot.instancesById);

  /// Resolves local adult classification for a single item outside a batch.
  bool isLocallyAdult(CanonicalMediaId mediaId) =>
      coverStore.isCanonicalMediaAdult(mediaId);

  /// Serializes [item] against [snapshot] with zero per-item SQLite queries.
  Map<String, Object?> serializeItem(
    CatalogItem item, {
    required CatalogEnrichmentSnapshot snapshot,
    required bool effectiveAdult,
    required bool isAdult,
  }) {
    final libraryItem = snapshot.libraryById[item.id];
    String? coverUrl;
    if (item.coverRef != null && item.coverRef!.isNotEmpty) {
      if (item.coverRef!.startsWith('/api/v1/covers/')) {
        coverUrl = item.coverRef;
      } else {
        final needsLibraryRatchet =
            isAdult && libraryItem != null && !libraryItem.isAdult;
        coverUrl = coverStore.registerCover(
          mediaId: item.id,
          isAdult: isAdult,
          remoteUrl: item.coverRef,
          skipLibraryRatchet: !needsLibraryRatchet,
        );
      }
    }
    final isBlocklisted = snapshot.blocklistedIds.contains(item.id);
    final availability = _resolveAvailability(
      item.id,
      libraryItem: libraryItem,
      activeRequest: snapshot.activeRequestById[item.id],
      effectiveAdult: effectiveAdult,
      isBlocklisted: isBlocklisted,
    );
    final links = <Map<String, Object?>>[];
    if (libraryItem != null &&
        (!libraryItem.isAdult || effectiveAdult) &&
        libraryItem.playbackUrl != null &&
        libraryItem.playbackUrl!.isNotEmpty) {
      final instance = libraryItem.instanceId != null
          ? snapshot.instancesById[libraryItem.instanceId!]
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
      mediaServerLinks: links,
    );
    if (isAdult) {
      serialized['isAdult'] = true;
    }
    if (isBlocklisted) {
      serialized['isBlocklisted'] = true;
    }
    return serialized;
  }

  /// Filters and serializes a flat list of [items] respecting [enabledDomains],
  /// [AdultPolicy], and optional filters in a single batched snapshot pass.
  List<Map<String, Object?>> enrichList(
    List<CatalogItem> items, {
    required Set<MediaType> enabledDomains,
    MediaType? requiredMediaType,
    String? requiredProviderId,
    required bool serverAllowAdult,
    required bool userAllowAdult,
    Map<String, int>? providerCounts,
  }) {
    final effectiveAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    );
    final candidates = <CatalogItem>[
      for (final item in items)
        if (enabledDomains.contains(item.id.mediaType) &&
            (requiredMediaType == null ||
                item.id.mediaType == requiredMediaType) &&
            (requiredProviderId == null ||
                requiredProviderId.isEmpty ||
                item.id.providerId.toLowerCase() == requiredProviderId))
          item,
    ];
    final snapshot = loadSnapshot(
      candidates.map((item) => item.id),
      effectiveAdult: effectiveAdult,
    );
    final visible = <Map<String, Object?>>[];
    for (final item in candidates) {
      final itemIsAdult = isItemAdult(item, snapshot: snapshot);
      if (!AdultPolicy.canView(
        isAdult: itemIsAdult,
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: userAllowAdult,
      )) {
        continue;
      }
      visible.add(
        serializeItem(
          item,
          snapshot: snapshot,
          effectiveAdult: effectiveAdult,
          isAdult: itemIsAdult,
        ),
      );
      if (providerCounts != null) {
        final providerKey = item.id.providerId.toLowerCase();
        providerCounts[providerKey] = (providerCounts[providerKey] ?? 0) + 1;
      }
    }
    return visible;
  }

  static String _resolveAvailability(
    CanonicalMediaId mediaId, {
    required LibraryItemRecord? libraryItem,
    required MediaRequestRecord? activeRequest,
    required bool effectiveAdult,
    required bool isBlocklisted,
  }) {
    if (libraryItem != null && (!libraryItem.isAdult || effectiveAdult)) {
      return 'available';
    }
    if (activeRequest != null) {
      return activeRequest.status == RequestStatus.pending
          ? 'pending'
          : 'requested';
    }
    if (isBlocklisted) {
      return 'blocklisted';
    }
    return 'none';
  }
}
