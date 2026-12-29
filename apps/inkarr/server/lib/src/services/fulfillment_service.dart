import 'dart:io';

import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:uniseerr_providers/uniseerr_providers.dart';

import '../clients/anilist_client.dart';
import '../clients/runner_rpc_client.dart';
import '../domain/inkarr_models.dart';
import '../pipeline/cbz_archive.dart';
import '../storage/inkarr_database.dart';
import 'extension_service.dart';
import 'library_service.dart';
import 'metadata_hydrator.dart';

/// Core Fulfillment Protocol v1 orchestrator for manga, comics, and doujinshi
/// catalog discovery, Prowlarr release search, requests, library browsing, and
/// explicit metadata hydration actions.
final class FulfillmentService {
  const FulfillmentService({
    required this.database,
    required this.extensionService,
    required this.runnerClient,
    required this.aniListClient,
    required this.coverCacheService,
    required this.prowlarrClient,
    required this.libraryService,
    required this.metadataHydrator,
    required this.webhookDispatcher,
    this.keigoSubClient,
    this.anilistEnabled = true,
    this.clock,
  });

  /// Standard Newznab Books/Comics categories for manga and doujinshi.
  static const List<int> mangaIndexerCategories = <int>[7000, 7030];

  final InkarrDatabase database;
  final ExtensionService extensionService;
  final RunnerRpcClient runnerClient;
  final AniListClient aniListClient;
  final CoverCacheService coverCacheService;
  final ProwlarrClient? prowlarrClient;
  final LibraryService libraryService;
  final MetadataHydrator metadataHydrator;
  final WebhookDispatcher webhookDispatcher;
  final KeigoSubClient? keigoSubClient;
  final bool anilistEnabled;
  final DateTime Function()? clock;

  ArrFulfillmentCoordinator get _coordinator => ArrFulfillmentCoordinator(
    manager: database.manager,
    requests: database.requests,
    jobs: database.jobs,
    coverCacheService: coverCacheService,
    webhookDispatcher: webhookDispatcher,
    clock: clock,
  );

  /// Returns Inkarr's Fulfillment Protocol v1 system status, capabilities, and
  /// active providers.
  Future<FulfillmentSystemStatus> getSystemStatus() async {
    final installed = await ProviderExtension.manifests();
    final approvedExtensions = extensionService.listExtensions(
      status: ExtensionStatus.approved,
    );
    final capabilities = <String>[
      'catalog',
      'requests',
      'library',
      if (anilistEnabled && installed.containsKey('anilist')) 'hydrate',
      if (prowlarrClient != null) 'releases',
      if (keigoSubClient?.isConfigured ?? false) 'subtitles',
      if (approvedExtensions.isNotEmpty) 'extensions',
    ];
    final providers = <FulfillmentProviderInfo>[
      if (anilistEnabled && installed.containsKey('anilist'))
        const FulfillmentProviderInfo(
          id: 'anilist',
          name: 'AniList (Metadata)',
          enabled: true,
          ecosystem: 'metadata',
        ),
      for (final extension in approvedExtensions)
        FulfillmentProviderInfo(
          id: extension.id,
          name: extension.name,
          enabled: extension.isApprovedAndMatched,
          ecosystem: extension.ecosystem.wireValue,
        ),
    ];
    return FulfillmentSystemStatus(
      appName: 'Inkarr',
      version: '0.9.0',
      mediaType: 'manga',
      capabilities: capabilities,
      providers: providers,
    );
  }

  /// Browses catalog items via the selected provider (`anilist` or an approved
  /// user extension).
  Future<RunnerCatalogPage> browseCatalog({
    String? providerId,
    String? query,
    String? mode,
    String? cursor,
    int page = 1,
    int? limit,
  }) async {
    final effectiveProvider = (providerId?.trim().isNotEmpty ?? false)
        ? providerId!.trim()
        : extensionService
              .listExtensions(status: ExtensionStatus.approved)
              .firstOrNull
              ?.id;
    if (effectiveProvider == null) {
      return const RunnerCatalogPage(items: <FulfillmentCatalogItem>[]);
    }

    if (effectiveProvider == 'anilist') {
      _requireAniListEnabled();
      final searchText = query?.trim() ?? '';
      if (searchText.isEmpty) {
        return const RunnerCatalogPage(items: <FulfillmentCatalogItem>[]);
      }
      final effectiveLimit = (limit ?? 24).clamp(1, 50);
      final results = await aniListClient.searchManga(
        query: searchText,
        page: page,
        limit: effectiveLimit,
      );
      return RunnerCatalogPage(
        items: results.map(_mapAniListSummary).toList(growable: false),
        hasMore: results.length >= effectiveLimit,
      );
    }

    final extension = _requireApprovedExtension(effectiveProvider);
    final result = await extensionService.withStagedExtension(
      extension.id,
      (stagedId) => runnerClient.browse(
        stagedId: stagedId,
        mode: mode,
        query: query,
        cursor: cursor,
        page: page,
        limit: limit,
        settings: extension.settings,
      ),
    );
    return RunnerCatalogPage(
      items: result.items
          .map((item) => _rewriteItemCover(extension, item))
          .toList(growable: false),
      hasMore: result.hasMore,
      nextCursor: result.nextCursor,
      warnings: result.warnings,
    );
  }

  /// Searches catalog items across the selected provider.
  Future<RunnerCatalogPage> searchCatalog({
    required String query,
    String? providerId,
    String? cursor,
    int page = 1,
    int? limit,
  }) async {
    final trimmedQuery = query.trim();
    if (trimmedQuery.isEmpty) {
      throw const ValidationError('Search query must not be empty.');
    }
    final effectiveProvider = (providerId?.trim().isNotEmpty ?? false)
        ? providerId!.trim()
        : extensionService
              .listExtensions(status: ExtensionStatus.approved)
              .firstOrNull
              ?.id;
    if (effectiveProvider == null) {
      return const RunnerCatalogPage(items: <FulfillmentCatalogItem>[]);
    }

    if (effectiveProvider == 'anilist') {
      _requireAniListEnabled();
      final effectiveLimit = (limit ?? 24).clamp(1, 50);
      final results = await aniListClient.searchManga(
        query: trimmedQuery,
        page: page,
        limit: effectiveLimit,
      );
      return RunnerCatalogPage(
        items: results.map(_mapAniListSummary).toList(growable: false),
        hasMore: results.length >= effectiveLimit,
      );
    }

    final extension = _requireApprovedExtension(effectiveProvider);
    final result = await extensionService.withStagedExtension(
      extension.id,
      (stagedId) => runnerClient.search(
        stagedId: stagedId,
        query: trimmedQuery,
        cursor: cursor,
        page: page,
        limit: limit,
        settings: extension.settings,
      ),
    );
    return RunnerCatalogPage(
      items: result.items
          .map((item) => _rewriteItemCover(extension, item))
          .toList(growable: false),
      hasMore: result.hasMore,
      nextCursor: result.nextCursor,
      warnings: result.warnings,
    );
  }

  /// Fetches full catalog metadata detail for one item.
  Future<FulfillmentCatalogDetail> getCatalogItem({
    required String providerId,
    required String externalId,
  }) async {
    if (providerId == 'anilist') {
      _requireAniListEnabled();
      final id = int.tryParse(externalId.trim());
      if (id == null || id <= 0) {
        throw const ValidationError('AniList externalId must be a numeric ID.');
      }
      final metadata = await aniListClient.fetchMangaById(id);
      if (metadata == null) {
        throw NotFoundError('AniList manga "$externalId" was not found.');
      }
      return _mapAniListDetail(metadata);
    }

    final extension = _requireApprovedExtension(providerId);
    final item = await extensionService.withStagedExtension(
      extension.id,
      (stagedId) => runnerClient.getItem(
        stagedId: stagedId,
        externalId: externalId,
        settings: extension.settings,
      ),
    );
    return _rewriteDetailCover(extension, item.detail);
  }

  /// Searches Prowlarr using Books/Comics categories (`7000`, `7030`).
  Future<List<FulfillmentReleaseCandidate>> searchReleases({
    required String query,
  }) async {
    final client = prowlarrClient;
    if (client == null) {
      throw const ServiceUnavailableError('Prowlarr is not configured.');
    }
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      throw const ValidationError('Release search query must not be empty.');
    }
    return client.search(query: trimmed, categories: mangaIndexerCategories);
  }

  /// Lists recent background queue jobs.
  List<JobRecord> listQueueJobs({int limit = 100}) =>
      _coordinator.listQueue(limit: limit);

  /// Persists a fulfillment request and enqueues a background job, returning
  /// the initial queued status snapshot for HTTP `202 Accepted`.
  Future<FulfillmentJobStatus> createRequest(
    FulfillmentRequestPayload payload,
  ) => _coordinator.createRequest(payload);

  /// Returns fulfillment statuses for [ids] (or recent requests when empty).
  List<FulfillmentJobStatus> getRequestsStatus(List<String> ids) =>
      _coordinator.getRequestsStatus(ids);

  /// Cancels an active fulfillment request idempotently. Returns `409 Conflict`
  /// when the request is already in a terminal `completed` or `failed` state.
  Future<FulfillmentJobStatus> cancelRequest(String remoteRequestId) =>
      _coordinator.cancelRequest(remoteRequestId);

  /// Lists promoted library items.
  List<FulfillmentLibraryItem> listLibrary({int page = 1, int limit = 50}) {
    final safePage = page < 1 ? 1 : page;
    final safeLimit = limit.clamp(1, 200);
    final offset = (safePage - 1) * safeLimit;
    return database.works
        .list(limit: safeLimit, offset: offset)
        .map((work) => work.toFulfillmentLibraryItem())
        .toList(growable: false);
  }

  /// Returns a single promoted library item.
  FulfillmentLibraryItem getLibraryItem(
    String externalId, {
    String? providerId,
  }) {
    final normalizedProvider = _normalizeOptionalProvider(providerId);
    final work = normalizedProvider != null
        ? database.works.findByKey(normalizedProvider, externalId)
        : database.works.findByExternalId(externalId);
    if (work == null) {
      throw NotFoundError('Library work "$externalId" was not found.');
    }
    return work.toFulfillmentLibraryItem();
  }

  /// Resolves a disk-cached hydrated cover, direct-child folder cover, or
  /// extracted CBZ cover image for a promoted library work without making
  /// outbound network requests.
  Future<CachedCoverImage> getLibraryCover(
    String externalId, {
    String? providerId,
  }) async {
    final normalizedProvider = _normalizeOptionalProvider(providerId);
    final work = normalizedProvider != null
        ? database.works.findByKey(normalizedProvider, externalId)
        : database.works.findByExternalId(externalId);
    if (work == null) {
      throw NotFoundError('Library work "$externalId" was not found.');
    }

    if (work.coverRef != null && work.coverRef!.isNotEmpty) {
      try {
        final hydrated = await coverCacheService.readCachedCover(
          work.coverRef!,
        );
        if (hydrated != null) {
          return hydrated;
        }
      } on ValidationError {
        // Ignore malformed legacy coverRef and fall through to local cover.
      }
    }

    File? folderCover;
    try {
      folderCover = await libraryService.cbzPackager.findLocalFolderCoverFile(
        work,
        maxCoverBytes: coverCacheService.maxCoverBytes,
      );
    } on DomainError {
      folderCover = null;
    }
    if (folderCover != null) {
      try {
        final stat = await folderCover.stat();
        final token = sha256Hex(
          'library-folder-cover|${folderCover.path}|'
          '${stat.modified.millisecondsSinceEpoch}|${stat.size}',
        );
        final cached = await coverCacheService.getOrComputeCachedCover(
          token,
          () async {
            final bytes = await readFileBytesBounded(
              folderCover!,
              maxBytes: coverCacheService.maxCoverBytes,
            );
            if (bytes == null || detectRasterImage(bytes) == null) {
              return null;
            }
            return bytes;
          },
        );
        if (cached != null) {
          return cached;
        }
      } on FileSystemException {
        // Fall through to CBZ extraction.
      } on DomainError {
        // Fall through to CBZ extraction.
      }
    }

    List<File> cbzFiles = const <File>[];
    try {
      cbzFiles = await libraryService.cbzPackager.resolveWorkCbzFiles(work);
    } on DomainError {
      cbzFiles = const <File>[];
    }
    final limit = cbzFiles.length < 3 ? cbzFiles.length : 3;
    for (var index = 0; index < limit; index++) {
      final cbzFile = cbzFiles[index];
      try {
        final stat = await cbzFile.stat();
        final token = sha256Hex(
          'library-cbz-cover|${cbzFile.path}|'
          '${stat.modified.millisecondsSinceEpoch}|${stat.size}',
        );
        final cached = await coverCacheService.getOrComputeCachedCover(
          token,
          () => extractCoverImageFromCbz(
            cbzFile,
            maxCoverBytes: coverCacheService.maxCoverBytes,
          ),
        );
        if (cached != null) {
          return cached;
        }
      } on FileSystemException {
        continue;
      } on DomainError {
        continue;
      }
    }

    throw NotFoundError(
      'Cover image was not found for library work "$externalId".',
    );
  }

  /// Executes a post-promotion library action (`hydrate`, `rescan`, or
  /// `reinject_comicinfo`).
  Future<FulfillmentActionResult> runLibraryAction({
    required String externalId,
    String? providerId,
    required String action,
    Map<String, Object?> parameters = const <String, Object?>{},
  }) async {
    final normalizedAction = action.trim().toLowerCase();
    final queryProvider = _normalizeOptionalProvider(providerId);
    final rawParamProvider = parameters['providerId'];
    final paramProvider = rawParamProvider is String
        ? _normalizeOptionalProvider(rawParamProvider)
        : null;
    if (queryProvider != null &&
        paramProvider != null &&
        queryProvider != paramProvider) {
      throw const ValidationError(
        'Conflicting providerId values in query and parameters.',
      );
    }
    final resolvedProviderId = queryProvider ?? paramProvider;
    switch (normalizedAction) {
      case 'rescan':
        final scannedCount = await libraryService.scanLibrary();
        return FulfillmentActionResult(
          ok: true,
          message: 'Library scan completed.',
          data: <String, Object?>{'scannedWorks': scannedCount},
        );

      case 'hydrate':
        final targetProviderId = parameters['targetProviderId'];
        final targetExternalId = parameters['targetExternalId'];
        if (targetProviderId is String &&
            targetProviderId.trim().isNotEmpty &&
            targetProviderId.trim().toLowerCase() != 'anilist') {
          if (targetExternalId is! String || targetExternalId.trim().isEmpty) {
            throw const ValidationError(
              'Parameter "targetExternalId" is required when refreshing metadata from a target source extension.',
            );
          }
          final result = await metadataHydrator.hydrateFromTargetSource(
            externalId: externalId,
            providerId: resolvedProviderId,
            targetProviderId: targetProviderId,
            targetExternalId: targetExternalId,
          );
          return FulfillmentActionResult(
            ok: true,
            message: 'Metadata refreshed from "${result.source}".',
            data: <String, Object?>{
              'source': result.source,
              'sourceExternalId': result.sourceExternalId,
              'updatedCbzFiles': result.updatedCbzFiles,
              'canonicalIds': result.workRecord.canonicalIds,
            },
          );
        }
        _requireAniListEnabled();
        final rawAnilistId = parameters['anilistId'] ?? targetExternalId;
        final int? anilistId;
        if (rawAnilistId == null ||
            (rawAnilistId is String && rawAnilistId.trim().isEmpty)) {
          anilistId = null;
        } else if (rawAnilistId is int) {
          if (rawAnilistId <= 0) {
            throw const ValidationError(
              'Parameter "anilistId" must be a positive integer.',
            );
          }
          anilistId = rawAnilistId;
        } else if (rawAnilistId is num &&
            rawAnilistId.isFinite &&
            rawAnilistId.toInt() == rawAnilistId) {
          final parsed = rawAnilistId.toInt();
          if (parsed <= 0) {
            throw const ValidationError(
              'Parameter "anilistId" must be a positive integer.',
            );
          }
          anilistId = parsed;
        } else if (rawAnilistId is String) {
          final parsed = int.tryParse(rawAnilistId.trim());
          if (parsed == null || parsed <= 0) {
            throw const ValidationError(
              'Parameter "anilistId" must be a positive integer.',
            );
          }
          anilistId = parsed;
        } else {
          throw const ValidationError(
            'Parameter "anilistId" must be a positive integer.',
          );
        }
        final query = parameters['query'] is String
            ? parameters['query'] as String
            : null;
        final result = await metadataHydrator.hydrateFromAniList(
          externalId: externalId,
          providerId: resolvedProviderId,
          anilistId: anilistId,
          query: query,
        );
        return FulfillmentActionResult(
          ok: true,
          message: 'Metadata refreshed from AniList.',
          data: <String, Object?>{
            'source': result.source,
            'sourceExternalId': result.sourceExternalId,
            'updatedCbzFiles': result.updatedCbzFiles,
            'canonicalIds': result.workRecord.canonicalIds,
          },
        );

      case 'reinject_comicinfo':
        final result = await metadataHydrator.reinjectComicInfo(
          externalId,
          providerId: resolvedProviderId,
        );
        return FulfillmentActionResult(
          ok: true,
          message: 'ComicInfo.xml re-injected.',
          data: <String, Object?>{'updatedCbzFiles': result.updatedCbzFiles},
        );

      default:
        throw ValidationError('Unsupported library action "$action".');
    }
  }

  void _requireAniListEnabled() {
    if (!anilistEnabled) {
      throw const ServiceUnavailableError('AniList integration is disabled.');
    }
  }

  InstalledExtension _requireApprovedExtension(String providerId) {
    final extension = database.extensions.getExtension(providerId);
    if (extension == null) {
      throw NotFoundError('Provider "$providerId" was not found.');
    }
    if (!extension.isApprovedAndMatched) {
      throw ForbiddenError(
        'Extension "$providerId" is not approved for execution.',
      );
    }
    return extension;
  }

  FulfillmentCatalogItem _mapAniListSummary(AniListMangaMetadata metadata) {
    final coverRef = metadata.coverImageUrl != null
        ? coverCacheService.registerCover(
            providerId: 'anilist',
            url: metadata.coverImageUrl!,
            useRunner: false,
          )
        : null;
    return FulfillmentCatalogItem(
      providerId: 'anilist',
      externalId: '${metadata.id}',
      canonicalUrl: metadata.siteUrl,
      title: metadata.title,
      subtitle: metadata.nativeTitle ?? metadata.romajiTitle,
      creators: metadata.authors,
      tags: metadata.tags,
      language: metadata.inferredLanguageIso,
      contentRating: metadata.isAdult ? 'nsfw' : 'safe',
      coverRef: coverRef,
    );
  }

  FulfillmentCatalogDetail _mapAniListDetail(AniListMangaMetadata metadata) {
    final coverRef = metadata.coverImageUrl != null
        ? coverCacheService.registerCover(
            providerId: 'anilist',
            url: metadata.coverImageUrl!,
            useRunner: false,
          )
        : null;
    return FulfillmentCatalogDetail(
      providerId: 'anilist',
      externalId: '${metadata.id}',
      canonicalUrl: metadata.siteUrl,
      title: metadata.title,
      subtitle: metadata.nativeTitle ?? metadata.romajiTitle,
      creators: metadata.authors,
      tags: metadata.tags,
      language: metadata.inferredLanguageIso,
      contentRating: metadata.isAdult ? 'nsfw' : 'safe',
      coverRef: coverRef,
      description: metadata.description,
      unitCount: metadata.chapters,
      releaseDate: metadata.startYear?.toString(),
    );
  }

  FulfillmentCatalogItem _rewriteItemCover(
    InstalledExtension extension,
    FulfillmentCatalogItem item,
  ) => ArrFulfillmentCoordinator.rewriteCatalogItemCover(
    providerId: extension.id,
    item: item,
    registerImage: (rawUrl) => _registerSafeExtensionImage(extension, rawUrl),
  );

  FulfillmentCatalogDetail _rewriteDetailCover(
    InstalledExtension extension,
    FulfillmentCatalogDetail detail,
  ) => ArrFulfillmentCoordinator.rewriteCatalogDetailCover(
    providerId: extension.id,
    detail: detail,
    registerImage: (rawUrl) => _registerSafeExtensionImage(extension, rawUrl),
  );

  String? _registerSafeExtensionImage(
    InstalledExtension extension,
    String? rawUrl,
  ) {
    final safeUrl = sanitizePublicCanonicalUrl(rawUrl);
    if (safeUrl == null) {
      return null;
    }
    final host = Uri.parse(safeUrl).host;
    return coverCacheService.registerCover(
      providerId: extension.id,
      url: safeUrl,
      allowedHosts: <String>[host],
      jpProxyPolicy: JpProxyPolicy.fallback403451,
      useRunner: true,
    );
  }

  static String? _normalizeOptionalProvider(String? rawProviderId) {
    if (rawProviderId == null) {
      return null;
    }
    final trimmed = rawProviderId.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
}
