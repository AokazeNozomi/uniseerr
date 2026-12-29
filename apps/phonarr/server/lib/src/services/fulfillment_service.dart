import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/jellyfin_notifier.dart';
import '../clients/runner_rpc_client.dart';
import '../domain/phonarr_models.dart';
import '../storage/phonarr_database.dart';
import 'extension_service.dart';
import 'extras_service.dart';
import 'library_promotion_service.dart';

/// Core Fulfillment Protocol v1 orchestrator for catalog, releases, requests,
/// queue inspection, library items, and post-promotion library actions.
final class FulfillmentService {
  const FulfillmentService({
    required this.database,
    required this.asmrDirectory,
    required this.extensionService,
    required this.runnerClient,
    required this.coverCacheService,
    required this.prowlarrClient,
    required this.libraryPromotionService,
    required this.extrasService,
    required this.jellyfinNotifier,
    required this.keigoSubClient,
    required this.webhookDispatcher,
    this.redactor,
    this.clock,
  });

  /// Standard Newznab audio categories (Audio, Audiobook, Lossless).
  static const List<int> audioIndexerCategories = <int>[3000, 3030, 3040];
  static const int maxCatalogLimit = 100;

  final PhonarrDatabase database;
  final Directory asmrDirectory;
  final ExtensionService extensionService;
  final RunnerRpcClient runnerClient;
  final CoverCacheService coverCacheService;
  final ProwlarrClient? prowlarrClient;
  final LibraryPromotionService libraryPromotionService;
  final ExtrasService extrasService;
  final JellyfinNotifier jellyfinNotifier;
  final KeigoSubClient keigoSubClient;
  final WebhookDispatcher webhookDispatcher;
  final SecretRedactor? redactor;
  final DateTime Function()? clock;

  ArrFulfillmentCoordinator get _coordinator => ArrFulfillmentCoordinator(
    manager: database.manager,
    requests: database.requests,
    jobs: database.jobs,
    coverCacheService: coverCacheService,
    webhookDispatcher: webhookDispatcher,
    clock: clock,
  );

  /// Returns Phonarr's system status, advertised capabilities, and providers.
  Future<FulfillmentSystemStatus> getSystemStatus() async {
    final approvedExtensions = extensionService.listExtensions(
      status: ExtensionStatus.approved,
    );
    final capabilities = <String>[
      'catalog',
      'requests',
      'library',
      'extras_cbz',
      if (prowlarrClient != null) 'releases',
      if (keigoSubClient.isConfigured) 'subtitles',
      if (keigoSubClient.isConfigured) 'lrc_modes',
      if (approvedExtensions.isNotEmpty) 'extensions',
    ];
    final providers = <FulfillmentProviderInfo>[
      for (final extension in approvedExtensions)
        FulfillmentProviderInfo(
          id: extension.id,
          name: extension.name,
          enabled: extension.isApprovedAndMatched,
          ecosystem: 'phonarr-px',
        ),
    ];
    return FulfillmentSystemStatus(
      appName: 'Phonarr',
      version: '0.9.0',
      mediaType: 'asmr',
      capabilities: capabilities,
      providers: providers,
    );
  }

  /// Browses the selected approved extension provider.
  Future<RunnerCatalogPage> browseCatalog({
    String? providerId,
    String? query,
    String? sort,
    int page = 1,
    int limit = 24,
  }) async {
    final safePage = page < 1 ? 1 : page;
    final safeLimit = limit.clamp(1, maxCatalogLimit);
    final effectiveProvider = (providerId?.trim().isNotEmpty ?? false)
        ? providerId!.trim()
        : extensionService
              .listExtensions(status: ExtensionStatus.approved)
              .firstOrNull
              ?.id;
    if (effectiveProvider == null) {
      return const RunnerCatalogPage(
        items: <FulfillmentCatalogItem>[],
        hasMore: false,
      );
    }

    final extension = _requireApprovedExtension(effectiveProvider);
    final result = await extensionService.withStagedExtension(
      extension.id,
      (stagedId) => runnerClient.browse(
        stagedId: stagedId,
        query: query,
        sort: sort,
        page: safePage,
        limit: safeLimit,
        settings: extension.settings,
      ),
    );
    return RunnerCatalogPage(
      items: result.items
          .map((item) => _rewriteItemCover(extension, item))
          .toList(growable: false),
      hasMore: result.hasMore,
    );
  }

  /// Searches catalog items across the selected provider.
  Future<RunnerCatalogPage> searchCatalog({
    required String query,
    String? providerId,
    int page = 1,
    int limit = 24,
  }) async {
    final trimmedQuery = query.trim();
    if (trimmedQuery.isEmpty) {
      throw const ValidationError('Search query must not be empty.');
    }
    final safePage = page < 1 ? 1 : page;
    final safeLimit = limit.clamp(1, maxCatalogLimit);
    final effectiveProvider = (providerId?.trim().isNotEmpty ?? false)
        ? providerId!.trim()
        : extensionService
              .listExtensions(status: ExtensionStatus.approved)
              .firstOrNull
              ?.id;
    if (effectiveProvider == null) {
      return const RunnerCatalogPage(
        items: <FulfillmentCatalogItem>[],
        hasMore: false,
      );
    }

    final extension = _requireApprovedExtension(effectiveProvider);
    final result = await extensionService.withStagedExtension(
      extension.id,
      (stagedId) => runnerClient.search(
        stagedId: stagedId,
        query: trimmedQuery,
        page: safePage,
        limit: safeLimit,
        settings: extension.settings,
      ),
    );
    return RunnerCatalogPage(
      items: result.items
          .map((item) => _rewriteItemCover(extension, item))
          .toList(growable: false),
      hasMore: result.hasMore,
    );
  }

  /// Fetches full catalog metadata detail for one item.
  Future<FulfillmentCatalogDetail> getCatalogItem({
    required String providerId,
    required String externalId,
  }) async {
    final extension = _requireApprovedExtension(providerId);
    final detail = await extensionService.withStagedExtension(
      extension.id,
      (stagedId) => runnerClient.getWorkDetail(
        stagedId: stagedId,
        externalId: externalId,
        settings: extension.settings,
      ),
    );
    return _rewriteDetailCover(extension, detail);
  }

  /// Searches Prowlarr using audio categories (`3000`, `3030`, `3040`).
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
    return client.search(query: trimmed, categories: audioIndexerCategories);
  }

  /// Lists recent background jobs from the persistent queue.
  List<JobRecord> listQueue({int limit = 100}) =>
      _coordinator.listQueue(limit: limit);

  /// Returns non-secret persisted application settings.
  Map<String, String> getSettings() => database.settings.getAll();

  /// Validates and persists non-secret application settings.
  void saveSettings(Map<String, String> updates) {
    final normalized = <String, String>{};
    for (final entry in updates.entries) {
      final key = entry.key;
      final value = entry.value;
      if (key == 'defaultLrcMode') {
        final mode = tryNormalizeLrcMode(value);
        if (mode == null) {
          throw ValidationError(
            'Setting "defaultLrcMode" must be one of: ${validLrcModes.join(', ')}.',
          );
        }
        normalized[key] = mode;
      } else if (key == 'preferLossless' || key == 'transcodeWavToFlac') {
        final lower = value.trim().toLowerCase();
        if (lower == 'true' || lower == '1' || lower == 'yes') {
          normalized[key] = 'true';
        } else if (lower == 'false' || lower == '0' || lower == 'no') {
          normalized[key] = 'false';
        } else {
          throw ValidationError('Setting "$key" must be a boolean value.');
        }
      } else {
        normalized[key] = value;
      }
    }
    database.settings.setMany(normalized);
  }

  /// Scans `ASMR_DIR` and reconciles discovered work folders with SQLite.
  Future<int> scanLibrary() => libraryPromotionService.scanLibrary();

  /// Persists a fulfillment request and enqueues a background job, returning
  /// the initial queued status snapshot for HTTP `202 Accepted`.
  Future<FulfillmentJobStatus> createRequest(
    FulfillmentRequestPayload payload,
  ) => _coordinator.createRequest(payload);

  /// Returns fulfillment statuses for [ids] (or recent requests when empty).
  List<FulfillmentJobStatus> getRequestsStatus(List<String> ids) =>
      _coordinator.getRequestsStatus(ids);

  /// Cancels an active fulfillment request and cancels queued jobs for it.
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

  /// Returns a single promoted library item, enriched with live KeigoSub status
  /// when configured.
  Future<FulfillmentLibraryItem> getLibraryItem(
    String externalId, {
    String? providerId,
  }) async {
    final work = database.works.resolveWork(externalId, providerId: providerId);
    if (work == null) {
      throw NotFoundError('Library work "$externalId" was not found.');
    }
    if (keigoSubClient.isConfigured) {
      try {
        final status = await keigoSubClient.getStatus(
          work.workCode ?? work.externalId,
        );
        final isError = status.status.trim().toLowerCase() == 'error';
        final rawError = status.raw['error'];
        final errorMessage = rawError is String && rawError.trim().isNotEmpty
            ? (redactor ?? SecretRedactor()).redactString(rawError.trim())
            : null;
        database.works.updateSubtitleState(
          providerId: work.providerId,
          externalId: work.externalId,
          subtitlesStatus: status.status,
          subtitlesError: isError ? errorMessage : null,
          clearSubtitlesError: !isError,
        );
        final updatedWork =
            database.works.findByKey(work.providerId, work.externalId) ?? work;
        return updatedWork.toFulfillmentLibraryItem();
      } on DomainError {
        return work.toFulfillmentLibraryItem(
          extraCapabilitiesState: const <String, Object?>{
            'subtitlesStatus': 'unavailable',
          },
        );
      }
    }
    return work.toFulfillmentLibraryItem();
  }

  /// Reads and magic-byte-verifies a promoted library work's `folder.jpg`
  /// cover image without following symlinks or escaping `asmrDirectory`.
  Future<CachedCoverImage> getLibraryCoverBytes(
    String externalId, {
    String? providerId,
  }) async {
    final work = database.works.resolveWork(externalId, providerId: providerId);
    if (work == null) {
      throw NotFoundError('Library work "$externalId" was not found.');
    }
    final workPath = resolvePathWithinRoot(asmrDirectory, work.relativePath);
    final relativeSegments = path.posix.split(
      work.relativePath.replaceAll(r'\', '/').trim(),
    );
    var walkedPath = asmrDirectory.path;
    for (final segment in relativeSegments) {
      if (segment.isEmpty || segment == '.') {
        continue;
      }
      if (segment == '..') {
        throw const ForbiddenError('Access outside library root is forbidden.');
      }
      walkedPath = path.join(walkedPath, segment);
      if (await FileSystemEntity.type(walkedPath, followLinks: false) ==
          FileSystemEntityType.link) {
        throw const ForbiddenError(
          'Access to symlink work directory is forbidden.',
        );
      }
    }
    if (await FileSystemEntity.type(workPath, followLinks: false) ==
        FileSystemEntityType.link) {
      throw const ForbiddenError(
        'Access to symlink work directory is forbidden.',
      );
    }
    final rawCoverPath = path.join(workPath, 'folder.jpg');
    if (await FileSystemEntity.type(rawCoverPath, followLinks: false) ==
        FileSystemEntityType.link) {
      throw const ForbiddenError('Access to symlink cover is forbidden.');
    }
    final coverPath = resolvePathWithinRoot(Directory(workPath), 'folder.jpg');
    final entityType = await FileSystemEntity.type(
      coverPath,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.link) {
      throw const ForbiddenError('Access to symlink cover is forbidden.');
    }
    if (entityType != FileSystemEntityType.file) {
      throw NotFoundError(
        'Cover image was not found for library work "$externalId".',
      );
    }
    final file = File(coverPath);
    final maxBytes = coverCacheService.maxCoverBytes;
    final stat = await file.stat();
    if (stat.size > maxBytes) {
      throw ValidationError(
        'Cover image exceeds maximum allowed size of $maxBytes bytes.',
      );
    }
    final handle = await file.open();
    final builder = BytesBuilder(copy: false);
    try {
      while (true) {
        final remaining = maxBytes + 1 - builder.length;
        final chunk = await handle.read(remaining);
        if (chunk.isEmpty) {
          break;
        }
        builder.add(chunk);
        if (builder.length > maxBytes) {
          throw ValidationError(
            'Cover image exceeds maximum allowed size of $maxBytes bytes.',
          );
        }
      }
    } finally {
      await handle.close();
    }
    final bytes = builder.takeBytes();
    final detected = detectRasterImage(bytes);
    if (detected == null) {
      throw NotFoundError(
        'Cover image was not found for library work "$externalId".',
      );
    }
    return CachedCoverImage(bytes: bytes, contentType: detected.mimeType);
  }

  /// Executes a post-promotion library action (`generate_subtitles`,
  /// `set_lrc_mode`, `export_extras_cbz`, or `rescan`).
  Future<FulfillmentActionResult> runLibraryAction({
    required String externalId,
    String? providerId,
    required String action,
    Map<String, Object?> parameters = const <String, Object?>{},
  }) async {
    final normalizedAction = action.trim().toLowerCase();
    if (normalizedAction == 'rescan') {
      final scannedCount = await libraryPromotionService.scanLibrary();
      jellyfinNotifier.scheduleRefresh();
      return FulfillmentActionResult(
        ok: true,
        message: 'Library scan completed.',
        data: <String, Object?>{'scannedWorks': scannedCount},
      );
    }

    final work = database.works.resolveWork(externalId, providerId: providerId);
    if (work == null) {
      throw NotFoundError('Library work "$externalId" was not found.');
    }
    final targetPath = resolvePathWithinRoot(asmrDirectory, work.relativePath);

    switch (normalizedAction) {
      case 'generate_subtitles':
        final effectiveLrcMode = resolveLrcMode(
          parameters['lrcMode'],
          fallback: database.settings.getDefaultLrcMode(),
        );
        final result = await libraryPromotionService.submitWorkForTranslation(
          providerId: work.providerId,
          externalId: work.externalId,
          workCode: work.workCode,
          targetPath: targetPath,
          title: work.title,
          circle: work.circle,
          voiceActors: work.voiceActors,
          sourceLanguage: parameters['sourceLanguage'] is String
              ? parameters['sourceLanguage'] as String
              : null,
          targetLanguage: parameters['targetLanguage'] is String
              ? parameters['targetLanguage'] as String
              : null,
          lrcMode: effectiveLrcMode,
        );
        return FulfillmentActionResult(
          ok: true,
          message: 'Subtitle generation job submitted.',
          data: result.toJson(),
        );

      case 'set_lrc_mode':
        final rawMode = parameters['lrcMode'] ?? parameters['mode'];
        final normalizedMode = tryNormalizeLrcMode(rawMode);
        if (normalizedMode == null) {
          throw ValidationError(
            'Parameter "lrcMode" must be one of: ${validLrcModes.join(', ')}.',
          );
        }
        final result = await keigoSubClient.renderLrc(
          targetPath: targetPath,
          lrcMode: normalizedMode,
        );
        if (result.ok) {
          database.works.updateSubtitleState(
            providerId: work.providerId,
            externalId: work.externalId,
            lrcMode: normalizedMode,
          );
        }
        return FulfillmentActionResult(
          ok: result.ok,
          message: 'LRC mode updated to "$normalizedMode".',
          data: result.toJson(),
        );

      case 'export_extras_cbz':
        final outputFile = await extrasService.exportExtrasCbzToDoujinshiDir(
          work.externalId,
          providerId: work.providerId,
        );
        return FulfillmentActionResult(
          ok: true,
          message: 'Extras CBZ exported.',
          data: <String, Object?>{'fileName': path.basename(outputFile.path)},
        );

      default:
        throw ValidationError('Unsupported library action "$action".');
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
    sanitizeAudioPreviewUrl: (rawUrl) =>
        _sanitizeAllowedExtensionUrl(extension, rawUrl),
  );

  String? _sanitizeAllowedExtensionUrl(
    InstalledExtension extension,
    String? rawUrl,
  ) {
    final safeUrl = sanitizePublicCanonicalUrl(rawUrl);
    if (safeUrl == null) {
      return null;
    }
    final host = Uri.parse(safeUrl).host;
    if (!isHostAllowedByPatterns(host, extension.allowedHosts)) {
      return null;
    }
    return safeUrl;
  }

  String? _registerSafeExtensionImage(
    InstalledExtension extension,
    String? rawUrl,
  ) {
    final safeUrl = _sanitizeAllowedExtensionUrl(extension, rawUrl);
    if (safeUrl == null) {
      return null;
    }
    return coverCacheService.registerCover(
      providerId: extension.id,
      url: safeUrl,
      allowedHosts: extension.allowedHosts,
      jpProxyPolicy: extension.jpProxyPolicy,
      useRunner: true,
    );
  }
}
