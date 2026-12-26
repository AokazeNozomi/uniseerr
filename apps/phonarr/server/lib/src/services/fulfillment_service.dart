import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/jellyfin_notifier.dart';
import '../clients/keigosub_client.dart';
import '../clients/runner_rpc_client.dart';

import '../pipeline/asmr_importer.dart';
import '../pipeline/extras_service.dart';
import '../storage/phonarr_database.dart';
import '../storage/phonarr_models.dart';
import 'cover_cache_service.dart';
import 'extension_service.dart';

/// Core Fulfillment Protocol v1 orchestrator for catalog, releases, requests,
/// library items, and post-promotion library actions.
final class FulfillmentService {
  const FulfillmentService({
    required this.database,
    required this.providerSession,
    required this.asmrDirectory,
    required this.extensionService,
    required this.runnerClient,
    required this.coverCacheService,
    required this.prowlarrClient,
    required this.asmrImporter,
    required this.extrasService,
    required this.jellyfinNotifier,
    required this.keigoSubClient,
    required this.webhookDispatcher,
  });

  /// Standard Newznab audio categories (Audio, Audiobook, Lossless).
  static const List<int> audioIndexerCategories = <int>[3000, 3030, 3040];
  static const Set<String> _validLrcModes = <String>{'en-only', 'bilingual'};
  static final Random _random = Random.secure();
  final ProviderSession providerSession;

  final PhonarrDatabase database;
  final Directory asmrDirectory;
  final ExtensionService extensionService;
  final RunnerRpcClient runnerClient;
  final CoverCacheService coverCacheService;
  final ProwlarrClient? prowlarrClient;
  final AsmrImporter asmrImporter;
  final ExtrasService extrasService;
  final JellyfinNotifier jellyfinNotifier;
  final KeigoSubClient keigoSubClient;
  final WebhookDispatcher webhookDispatcher;

  /// Returns Phonarr's system status, advertised capabilities, and providers.
  Future<FulfillmentSystemStatus> getSystemStatus() async {
    final installed = await ProviderExtension.manifests();
    final stores = Map.of(installed)
      ..removeWhere((_, m) => m['cookieDomain'] is! String);
    final approvedExtensions = extensionService.listExtensions(
      status: ExtensionStatus.approved,
    );
    final capabilities = <String>[
      'catalog',
      'requests',
      'library',
      if (stores.values.any((store) => store['accountUnavailable'] == null))
        'provider_session',
      'extras_cbz',
      if (prowlarrClient != null && installed.containsKey('prowlarr'))
        'releases',
      if (keigoSubClient.isConfigured) 'subtitles',
      if (keigoSubClient.isConfigured) 'lrc_modes',
      if (approvedExtensions.isNotEmpty) 'extensions',
    ];
    final providers = <FulfillmentProviderInfo>[
      for (final entry in stores.entries)
        FulfillmentProviderInfo(
          id: entry.key,
          name: entry.value['name']! as String,
          enabled: true,
          ecosystem: 'retail',
        ),
      for (final extension in approvedExtensions.where(
        (e) => !stores.containsKey(e.id),
      ))
        FulfillmentProviderInfo(
          id: extension.id,
          name: extension.name,
          enabled: extension.isApprovedAndMatched,
          ecosystem: 'phonarr-px',
        ),
    ];
    return FulfillmentSystemStatus(
      appName: 'Phonarr',
      version: '0.1.1',
      mediaType: 'asmr',
      capabilities: capabilities,
      providers: providers,
    );
  }

  /// Browses the selected store or approved community provider.
  Future<List<FulfillmentCatalogItem>> browseCatalog({
    String? providerId,
    String? query,
    String? sort,
    int page = 1,
    int limit = 24,
  }) async {
    final effectiveProvider = (providerId?.trim().isNotEmpty ?? false)
        ? providerId!.trim()
        : await ProviderExtension.defaultStore();
    if (effectiveProvider == null) return [];
    if ((await ProviderExtension.stores()).containsKey(effectiveProvider)) {
      final entries = await providerSession.items(
        0,
        effectiveProvider,
        'browse',
        query: query,
        page: page,
      );
      return entries
          .map(
            (item) => FulfillmentCatalogItem.fromJson(
              _catalogItem(effectiveProvider, item),
            ),
          )
          .toList();
    }

    final extension = _requireApprovedExtension(effectiveProvider);
    final items = await extensionService.withStagedExtension(
      extension.id,
      (stagedId) => runnerClient.browse(
        stagedId: stagedId,
        query: query,
        sort: sort,
        page: page,
        limit: limit,
        settings: extension.settings,
      ),
    );
    return items
        .map((item) => _rewriteItemCover(extension, item))
        .toList(growable: false);
  }

  /// Searches catalog items across the selected provider.
  Future<List<FulfillmentCatalogItem>> searchCatalog({
    required String query,
    String? providerId,
    int page = 1,
    int limit = 24,
  }) async {
    final trimmedQuery = query.trim();
    if (trimmedQuery.isEmpty) {
      throw const ValidationError('Search query must not be empty.');
    }
    final effectiveProvider = (providerId?.trim().isNotEmpty ?? false)
        ? providerId!.trim()
        : await ProviderExtension.defaultStore();
    if (effectiveProvider == null) return [];
    if ((await ProviderExtension.stores()).containsKey(effectiveProvider)) {
      final entries = await providerSession.items(
        0,
        effectiveProvider,
        'search',
        query: query,
        page: page,
      );
      return entries
          .map(
            (item) => FulfillmentCatalogItem.fromJson(
              _catalogItem(effectiveProvider, item),
            ),
          )
          .toList();
    }

    final extension = _requireApprovedExtension(effectiveProvider);
    final items = await extensionService.withStagedExtension(
      extension.id,
      (stagedId) => runnerClient.search(
        stagedId: stagedId,
        query: trimmedQuery,
        page: page,
        limit: limit,
        settings: extension.settings,
      ),
    );
    return items
        .map((item) => _rewriteItemCover(extension, item))
        .toList(growable: false);
  }

  /// Fetches full catalog metadata detail for one item.
  Future<FulfillmentCatalogDetail> getCatalogItem({
    required String providerId,
    required String externalId,
  }) async {
    if ((await ProviderExtension.stores()).containsKey(providerId)) {
      final entries = await providerSession.items(
        0,
        providerId,
        'detail',
        externalId: externalId,
      );
      if (entries.isEmpty) throw const NotFoundError('Work not found.');
      return FulfillmentCatalogDetail.fromJson(
        _catalogItem(providerId, entries.first),
      );
    }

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
    String? providerId,
    String? externalId,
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

  /// Persists a fulfillment request and enqueues a background job, returning
  /// the initial queued status snapshot for HTTP `202 Accepted`.
  Future<FulfillmentJobStatus> createRequest(
    FulfillmentRequestPayload payload,
  ) async {
    if (payload.externalId.trim().isEmpty || payload.title.trim().isEmpty) {
      throw const ValidationError(
        'Request requires non-empty externalId and title.',
      );
    }
    final providerId = (payload.providerId?.trim().isNotEmpty ?? false)
        ? payload.providerId!.trim()
        : await ProviderExtension.defaultStore() ?? 'local';
    final now = DateTime.now().toUtc().toIso8601String();
    if (payload.releaseOverride == null) {
      final store = (await ProviderExtension.stores())[providerId];
      if (store?['downloadProtocol'] == 'originals-v1') {
        final userId = payload.requestedByUserId;
        if (userId == null ||
            (await providerSession.invoke(
                  userId,
                  providerId,
                  'sessionStatus',
                  {},
                ))['downloads'] !=
                true) {
          throw const ForbiddenError(
            'Authorize original downloads for this instance in Account.',
          );
        }
      }
      if (store?['fulfillmentUnavailable'] case final String reason) {
        throw ServiceUnavailableError(reason);
      }
    }
    final remoteRequestId = _generateRequestId();
    final isAdult = payload.options['isAdult'] == true;

    final record = FulfillmentRequestRecord(
      remoteRequestId: remoteRequestId,
      uniseerrRequestId: payload.uniseerrRequestId,
      providerId: providerId,
      externalId: payload.externalId.trim(),
      title: payload.title.trim(),
      requestedBy: payload.requestedBy.trim(),
      requestedByUserId: payload.requestedByUserId,
      status: 'queued',
      progressPercent: 0,
      stage: 'queued',
      message: 'Request queued for fulfillment.',
      isAdult: isAdult,
      createdAt: now,
      updatedAt: now,
    );
    database.manager.runInImmediateTransaction((_) {
      database.requests.insert(record);
      database.jobs.enqueue(
        jobType: 'fulfill_request',
        payload: <String, Object?>{
          'remoteRequestId': remoteRequestId,
          'request': payload.toJson(),
        },
      );
    });

    final status = record.toJobStatus();
    await webhookDispatcher.dispatch(
      FulfillmentWebhookEvent(
        instanceId: webhookDispatcher.instanceId,
        remoteRequestId: remoteRequestId,
        uniseerrRequestId: record.uniseerrRequestId,
        status: status.status,
        progressPercent: status.progressPercent,
        stage: status.stage,
        isAdult: record.isAdult,
      ),
    );
    return status;
  }

  /// Returns fulfillment statuses for [ids] (or recent requests when empty).
  List<FulfillmentJobStatus> getRequestsStatus(List<String> ids) {
    final records = ids.isEmpty
        ? database.requests.listRecent()
        : database.requests.listByIds(ids);
    return records
        .map((record) => record.toJobStatus())
        .toList(growable: false);
  }

  /// Cancels an active fulfillment request and cancels queued jobs for it.
  Future<FulfillmentJobStatus> cancelRequest(String remoteRequestId) async {
    final result = database.manager.runInImmediateTransaction((_) {
      final existing = database.requests.findById(remoteRequestId);
      if (existing == null) {
        throw NotFoundError('Request "$remoteRequestId" was not found.');
      }
      if (existing.status == 'cancelled') {
        return (record: existing, transitioned: false);
      }
      if (existing.status == 'completed' || existing.status == 'failed') {
        throw ConflictError(
          'Cannot cancel request "${existing.remoteRequestId}" '
          'because it is already ${existing.status}.',
        );
      }
      database.jobs.cancelForRequest(remoteRequestId);
      final updated = database.requests.updateProgress(
        remoteRequestId: remoteRequestId,
        status: 'cancelled',
        progressPercent: existing.progressPercent,
        stage: 'cancelled',
        message: 'Request cancelled by caller.',
      )!;
      return (record: updated, transitioned: true);
    });
    if (result.transitioned) {
      await webhookDispatcher.dispatch(
        FulfillmentWebhookEvent(
          instanceId: webhookDispatcher.instanceId,
          remoteRequestId: result.record.remoteRequestId,
          uniseerrRequestId: result.record.uniseerrRequestId,
          status: result.record.status,
          progressPercent: result.record.progressPercent,
          stage: result.record.stage,
          isAdult: result.record.isAdult,
        ),
      );
    }
    return result.record.toJobStatus();
  }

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
  Future<FulfillmentLibraryItem> getLibraryItem(String externalId) async {
    final work = database.works.findByExternalId(externalId);
    if (work == null) {
      throw NotFoundError('Library work "$externalId" was not found.');
    }
    final extraState = <String, Object?>{};
    if (keigoSubClient.isConfigured) {
      try {
        final status = await keigoSubClient.getStatus(
          work.workCode ?? work.externalId,
        );
        extraState['subtitlesStatus'] = status.status;
      } on DomainError {
        extraState['subtitlesStatus'] = 'unavailable';
      }
    }
    return work.toFulfillmentLibraryItem(extraCapabilitiesState: extraState);
  }

  /// Executes a post-promotion library action (`generate_subtitles`,
  /// `set_lrc_mode`, `export_extras_cbz`, or `rescan`).
  Future<FulfillmentActionResult> runLibraryAction({
    required String externalId,
    required String action,
    Map<String, Object?> parameters = const <String, Object?>{},
  }) async {
    final normalizedAction = action.trim().toLowerCase();
    if (normalizedAction == 'rescan') {
      final scannedCount = await asmrImporter.scanLibrary();
      jellyfinNotifier.scheduleRefresh();
      return FulfillmentActionResult(
        ok: true,
        message: 'Library scan completed.',
        data: <String, Object?>{'scannedWorks': scannedCount},
      );
    }

    final work = database.works.findByExternalId(externalId);
    if (work == null) {
      throw NotFoundError('Library work "$externalId" was not found.');
    }
    final targetPath = resolvePathWithinRoot(asmrDirectory, work.relativePath);

    switch (normalizedAction) {
      case 'generate_subtitles':
        final scriptsDir = Directory(path.join(targetPath, '_scripts'));
        final scriptPaths = <String>[];
        final scriptsDirType = await FileSystemEntity.type(
          scriptsDir.path,
          followLinks: false,
        );
        if (scriptsDirType == FileSystemEntityType.link) {
          throw const ForbiddenError(
            'Refusing to read symlinked _scripts directory.',
          );
        }
        if (scriptsDirType == FileSystemEntityType.directory) {
          await for (final entity in scriptsDir.list(followLinks: false)) {
            final entityType = await FileSystemEntity.type(
              entity.path,
              followLinks: false,
            );
            if (entityType == FileSystemEntityType.link) {
              throw const ForbiddenError(
                'Refusing to submit symlinked script file.',
              );
            }
            if (entityType == FileSystemEntityType.file) {
              scriptPaths.add(entity.path);
            }
          }
          scriptPaths.sort();
        }
        final rawEffectiveMode = parameters['lrcMode'] is String
            ? (parameters['lrcMode'] as String).trim().toLowerCase()
            : database.settings.getDefaultLrcMode();
        final effectiveLrcMode = rawEffectiveMode == 'en'
            ? 'en-only'
            : rawEffectiveMode;
        if (!_validLrcModes.contains(effectiveLrcMode)) {
          throw ValidationError(
            'Parameter "lrcMode" must be one of: ${_validLrcModes.join(', ')}.',
          );
        }
        final result = await keigoSubClient.submitJob(
          externalId: work.workCode ?? work.externalId,
          targetPath: targetPath,
          title: work.title,
          groupName: work.circle,
          castNames: work.voiceActors,
          scriptPaths: scriptPaths,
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
        final normalizedMode = rawMode is String
            ? (rawMode.trim().toLowerCase() == 'en'
                  ? 'en-only'
                  : rawMode.trim().toLowerCase())
            : '';
        if (!_validLrcModes.contains(normalizedMode)) {
          throw ValidationError(
            'Parameter "lrcMode" must be one of: ${_validLrcModes.join(', ')}.',
          );
        }
        final result = await keigoSubClient.renderLrc(
          targetPath: targetPath,
          lrcMode: normalizedMode,
        );
        return FulfillmentActionResult(
          ok: result.ok,
          message: 'LRC mode updated to "$normalizedMode".',
          data: result.toJson(),
        );

      case 'export_extras_cbz':
        final outputFile = await extrasService.exportExtrasCbzToDoujinshiDir(
          work.externalId,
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

  Map<String, Object?> _catalogItem(String id, Map<String, Object?> item) {
    final cover = item['coverRef'];
    return {
      ...item,
      'providerId': id,
      if (cover is String)
        'coverRef': coverCacheService.registerCover(providerId: id, url: cover),
    };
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
  ) {
    final safeCanonicalUrl = _sanitizeCanonicalUrl(item.canonicalUrl);
    final coverToken = _registerSafeExtensionImage(extension, item.coverRef);
    return FulfillmentCatalogItem(
      providerId: extension.id,
      externalId: item.externalId,
      canonicalUrl: safeCanonicalUrl,
      title: item.title,
      subtitle: item.subtitle,
      creators: item.creators,
      tags: item.tags,
      language: item.language,
      contentRating: item.contentRating,
      coverRef: coverToken,
      metrics: item.metrics,
    );
  }

  FulfillmentCatalogDetail _rewriteDetailCover(
    InstalledExtension extension,
    FulfillmentCatalogDetail detail,
  ) {
    final safeCanonicalUrl = _sanitizeCanonicalUrl(detail.canonicalUrl);
    final coverToken = _registerSafeExtensionImage(extension, detail.coverRef);
    final safePreviewRefs = <String>[];
    for (final rawPreview in detail.previewRefs) {
      final token = _registerSafeExtensionImage(extension, rawPreview);
      if (token != null) {
        safePreviewRefs.add(token);
      }
    }
    final safeAudioPreviewRef = _sanitizeAllowedExtensionUrl(
      extension,
      detail.audioPreviewRef,
    );
    return FulfillmentCatalogDetail(
      providerId: extension.id,
      externalId: detail.externalId,
      canonicalUrl: safeCanonicalUrl,
      title: detail.title,
      subtitle: detail.subtitle,
      creators: detail.creators,
      tags: detail.tags,
      language: detail.language,
      contentRating: detail.contentRating,
      coverRef: coverToken,
      metrics: detail.metrics,
      description: detail.description,
      previewRefs: safePreviewRefs,
      audioPreviewRef: safeAudioPreviewRef,
      unitCount: detail.unitCount,
      releaseDate: detail.releaseDate,
    );
  }

  String? _sanitizeCanonicalUrl(String? rawUrl) {
    if (rawUrl == null || rawUrl.trim().isEmpty) {
      return null;
    }
    return validateStrictPublicHttpUrl(rawUrl)?.toString();
  }

  String? _sanitizeAllowedExtensionUrl(
    InstalledExtension extension,
    String? rawUrl,
  ) {
    if (rawUrl == null || rawUrl.trim().isEmpty) {
      return null;
    }
    final validated = validateStrictPublicHttpUrl(rawUrl);
    if (validated == null) {
      return null;
    }
    if (!isHostAllowedByPatterns(validated.host, extension.allowedHosts)) {
      return null;
    }
    return validated.toString();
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

  static String _generateRequestId() {
    final bytes = List<int>.generate(12, (_) => _random.nextInt(256));
    return 'req_${bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join()}';
  }
}
