import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/runner_rpc_client.dart';
import '../domain/inkarr_models.dart';
import '../storage/inkarr_database.dart';
import 'download_import_runner.dart';
import 'extension_fulfillment_runner.dart';
import 'extension_service.dart';
import 'fulfillment_service.dart';
import 'library_service.dart';
import 'metadata_hydrator.dart';

/// Persistent SQLite-backed background worker executing manga/doujinshi
/// fulfillment, Prowlarr download polling, cumulative multi-archive extraction,
/// CBZ packaging, Komga scan notification, and signed webhook dispatch.
final class JobWorker extends ArrJobWorkerBase {
  JobWorker({
    required this.database,
    required super.dataDirectory,
    required this.extensionService,
    required this.runnerClient,
    required this.libraryService,
    required super.webhookDispatcher,
    this.metadataHydrator,
    this.keigoSubClient,
    this.anilistEnabled = true,
    ProwlarrClient? prowlarrClient,
    SabnzbdClient? sabnzbdClient,
    QbittorrentClient? qbittorrentClient,
    RemotePathMapper? remotePathMapper,
    ArchiveExtractor? archiveExtractor,
    this.archiveQuotas = const ArchiveQuotas(),
    this.maxArchiveCount = ArchiveExtractionSession.defaultMaxArchiveCount,
    int maxConcurrentDownloads = 2,
    int maxConcurrentPackaging = 2,
    int? maxInFlightJobs,
    super.pollInterval = const Duration(seconds: 2),
    super.baseBackoff = const Duration(seconds: 15),
    super.maxBackoff = const Duration(hours: 1),
    super.downloadPollDelay = const Duration(seconds: 20),
    this.maxPageBytes = defaultMaxPageBytes,
    this.maxPlanEntries = defaultMaxPlanEntries,
    this.maxTotalDownloadBytes = defaultMaxTotalDownloadBytes,
    super.maxPollAttempts = defaultMaxPollAttempts,
    super.redactor,
    Logger? logger,
    super.clock,
  }) : _downloadGate = ConcurrencyGate(maxConcurrentDownloads),
       _packageGate = ConcurrencyGate(maxConcurrentPackaging),
       super(
         requests: database.requests,
         jobs: database.jobs,
         maxInFlightJobs:
             maxInFlightJobs ??
             (maxConcurrentDownloads + maxConcurrentPackaging),
         logger: logger ?? Logger('inkarr.worker'),
       ) {
    final downloadPoller = ArrDownloadPoller(
      dataDirectory: dataDirectory,
      category: 'manga',
      prowlarrClient: prowlarrClient,
      sabnzbdClient: sabnzbdClient,
      qbittorrentClient: qbittorrentClient,
      remotePathMapper: remotePathMapper,
      redactor: redactor,
    );
    final archiveSession = ArchiveExtractionSession(
      archiveExtractor: archiveExtractor,
      archiveQuotas: archiveQuotas,
      maxArchiveCount: maxArchiveCount,
    );
    _extensionRunner = ExtensionFulfillmentRunner(
      extensionService: extensionService,
      runnerClient: runnerClient,
      libraryService: libraryService,
      downloadGate: _downloadGate,
      packageGate: _packageGate,
      maxPageBytes: maxPageBytes,
      maxPlanEntries: maxPlanEntries,
      maxTotalDownloadBytes: maxTotalDownloadBytes,
      isRequestInactive: isRequestInactive,
      updateAndNotify: updateAndNotify,
      maybeAutoHydrateAniList: _maybeAutoHydrateAniList,
      maybeSubmitKeigoSub: _maybeSubmitKeigoSub,
    );
    _downloadRunner = DownloadImportRunner(
      database: database,
      dataDirectory: dataDirectory,
      downloadPoller: downloadPoller,
      archiveSession: archiveSession,
      libraryService: libraryService,
      downloadGate: _downloadGate,
      packageGate: _packageGate,
      downloadPollDelay: downloadPollDelay,
      maxPollAttempts: maxPollAttempts,
      clock: clock,
      isRequestInactive: isRequestInactive,
      updateAndNotify: updateAndNotify,
      maybeAutoHydrateAniList: _maybeAutoHydrateAniList,
      maybeSubmitKeigoSub: _maybeSubmitKeigoSub,
    );
  }

  static const int defaultMaxPageBytes = 64 * 1024 * 1024;
  static const int defaultMaxPlanEntries = 2000;
  static const int defaultMaxTotalDownloadBytes = 8 * 1024 * 1024 * 1024;
  static const int defaultMaxPollAttempts = 180;

  final InkarrDatabase database;
  final ExtensionService extensionService;
  final RunnerRpcClient runnerClient;
  final LibraryService libraryService;
  final MetadataHydrator? metadataHydrator;
  final KeigoSubClient? keigoSubClient;
  final bool anilistEnabled;
  final ArchiveQuotas archiveQuotas;
  final int maxArchiveCount;
  final ConcurrencyGate _downloadGate;
  final ConcurrencyGate _packageGate;
  final int maxPageBytes;
  final int maxPlanEntries;
  final int maxTotalDownloadBytes;
  late final ExtensionFulfillmentRunner _extensionRunner;
  late final DownloadImportRunner _downloadRunner;

  @override
  Future<bool> handlePollDownload(JobRecord job) =>
      _downloadRunner.handlePollDownload(job);

  @override
  Future<void> handleImportDirectory(JobRecord job) =>
      _downloadRunner.handleImportDirectory(job);

  @override
  Future<void> handleFulfillRequest(JobRecord job) async {
    final remoteRequestId = job.payload['remoteRequestId'];
    final rawRequest = job.payload['request'];
    if (remoteRequestId is! String || rawRequest is! Map) {
      throw const ValidationError('Malformed fulfill_request job payload.');
    }
    if (isRequestInactive(remoteRequestId)) {
      return;
    }
    final request = FulfillmentRequestPayload.fromJson(
      stringKeyMap(rawRequest),
    );
    final providerId = (request.providerId?.trim().isNotEmpty ?? false)
        ? request.providerId!.trim()
        : 'local';
    if (request.translate && request.options['translateOnly'] == true) {
      await _handleTranslateOnlyRequest(
        remoteRequestId: remoteRequestId,
        providerId: providerId,
        request: request,
      );
      return;
    }
    if (request.releaseOverride != null) {
      await _downloadRunner.grabReleaseOverride(
        remoteRequestId: remoteRequestId,
        request: request,
      );
      return;
    }

    final workTempDir = Directory(
      path.join(dataDirectory.path, '.downloads', remoteRequestId),
    );
    try {
      final resolution = await resolveExtensionTarget<InstalledExtension>(
        remoteRequestId: remoteRequestId,
        providerId: providerId,
        request: request,
        getExtension: database.extensions.getExtension,
        listApprovedExtensions: () => database.extensions.listExtensions(
          status: ExtensionStatus.approved,
        ),
        isApprovedAndMatched: (extension) => extension.isApprovedAndMatched,
        extensionIdOf: (extension) => extension.id,
        allowedHostsOf: (extension) => extension.allowedHosts,
        searchExtension: (extension, query) =>
            extensionService.withStagedExtension(
              extension.id,
              (stagedId) => runnerClient.search(
                stagedId: stagedId,
                query: query,
                page: 1,
                limit: 20,
                settings: extension.settings,
              ),
            ),
      );
      if (isRequestInactive(remoteRequestId)) {
        return;
      }
      final resolved = resolution.match;
      if (resolved == null) {
        final matchedRelease = await searchProwlarrFallback(
          downloadPoller: _downloadRunner.downloadPoller,
          remoteRequestId: remoteRequestId,
          request: request,
          categories: FulfillmentService.mangaIndexerCategories,
        );
        if (isRequestInactive(remoteRequestId)) {
          return;
        }
        if (matchedRelease != null) {
          await _downloadRunner.grabMatchedRelease(
            remoteRequestId: remoteRequestId,
            request: request,
            guid: matchedRelease.guid,
            indexerId: matchedRelease.indexerId,
            releaseTitle: matchedRelease.title,
          );
          return;
        }
        final transientError = resolution.transientError;
        if (transientError != null) {
          Error.throwWithStackTrace(
            transientError,
            resolution.transientStackTrace ?? StackTrace.current,
          );
        }
        throw TerminalJobError(
          'No approved extension or configured Prowlarr indexer could fulfill '
          '"${request.title}" (provider="$providerId"). '
          'Install/approve a matching extension or configure Prowlarr in Inkarr.',
        );
      }
      final canonicalWorkExternalId = database.works
          .findByKey(resolved.extension.id, request.externalId)
          ?.canonicalIds[resolved.extension.id]
          ?.trim();
      final effectiveResolvedExternalId =
          resolved.externalId != request.externalId
          ? resolved.externalId
          : (canonicalWorkExternalId != null &&
                    canonicalWorkExternalId.isNotEmpty
                ? canonicalWorkExternalId
                : resolved.externalId);
      await _extensionRunner.run(
        remoteRequestId: remoteRequestId,
        request: request,
        extension: resolved.extension,
        workTempDir: workTempDir,
        resolvedExternalId: effectiveResolvedExternalId,
      );
    } finally {
      await deleteDirectoryBestEffort(workTempDir);
    }
  }

  Future<void> _handleTranslateOnlyRequest({
    required String remoteRequestId,
    required String providerId,
    required FulfillmentRequestPayload request,
  }) async {
    final workCode = extractRequestWorkCode(request);
    final existingWork =
        database.works.findByKey(providerId, request.externalId) ??
        database.works.findByExternalId(request.externalId) ??
        (workCode != null
            ? (database.works.findByKey(providerId, workCode) ??
                  database.works.findByExternalId(workCode))
            : null);

    if (existingWork != null) {
      final client = keigoSubClient;
      if (client == null || !client.isConfigured) {
        throw const TerminalJobError(
          'Translation requested, but KeigoSub is not configured.',
        );
      }
      final relative = existingWork.relativePath.replaceAll(r'\', '/');
      final Directory root;
      final String innerPath;
      if (relative.startsWith('doujinshi/')) {
        root = libraryService.cbzPackager.doujinshiDirectory;
        innerPath = relative.substring('doujinshi/'.length);
      } else if (relative.startsWith('manga/')) {
        root = libraryService.cbzPackager.mangaDirectory;
        innerPath = relative.substring('manga/'.length);
      } else {
        throw ForbiddenError(
          'Unrecognized library root prefix in "${existingWork.relativePath}".',
        );
      }
      final targetPath = resolvePathWithinRoot(root, innerPath);
      final targetType = await FileSystemEntity.type(
        targetPath,
        followLinks: false,
      );
      if (targetType == FileSystemEntityType.link) {
        throw const ForbiddenError(
          'Refusing to submit symlinked library target to KeigoSub.',
        );
      }
      try {
        await client.submitJob(
          externalId: existingWork.externalId,
          targetPath: targetPath,
          title: existingWork.title,
          groupName: existingWork.authors.isNotEmpty
              ? existingWork.authors.first
              : null,
          source: 'inkarr',
        );
      } on DomainError catch (error) {
        throw TerminalJobError(redactor.redactString(error.message));
      }
      await updateAndNotify(
        remoteRequestId: remoteRequestId,
        status: 'completed',
        progressPercent: 100,
        stage: 'translated',
        message: 'Submitted to KeigoSub for translation.',
        libraryExternalId: existingWork.externalId,
        isAdult: existingWork.isAdult,
      );
      return;
    }

    if (await tryAttachTranslateToActiveRequest(
      remoteRequestId: remoteRequestId,
      providerId: providerId,
      request: request,
    )) {
      return;
    }

    throw TerminalJobError(
      'Work "${request.title}" is not in the library or active queue yet; '
      'cannot submit translation-only request.',
    );
  }

  Future<void> _maybeSubmitKeigoSub({
    String? remoteRequestId,
    required FulfillmentRequestPayload request,
    required MangaWorkRecord workRecord,
    required File lastCbzFile,
    required List<String> warnings,
  }) async {
    final translateNeeded =
        request.translate ||
        (remoteRequestId != null &&
            database.requests.isTranslateRequested(remoteRequestId));
    if (!translateNeeded) {
      return;
    }
    final client = keigoSubClient;
    if (client == null || !client.isConfigured) {
      warnings.add('Translation requested, but KeigoSub is not configured.');
      return;
    }
    final promotedTargetPath = workRecord.relativePath.startsWith('doujinshi/')
        ? lastCbzFile.path
        : lastCbzFile.parent.path;
    try {
      await client.submitJob(
        externalId: workRecord.externalId,
        targetPath: promotedTargetPath,
        title: workRecord.title,
        groupName: workRecord.authors.isNotEmpty
            ? workRecord.authors.first
            : null,
        source: 'inkarr',
      );
    } on DomainError catch (error) {
      final message = redactor.redactString(error.message);
      logger.warning(
        'Non-fatal KeigoSub submission failed for "${workRecord.externalId}": '
        '$message',
      );
      warnings.add('KeigoSub submission skipped: $message');
    }
  }

  Future<void> _maybeAutoHydrateAniList({
    required String providerId,
    required String externalId,
    required List<String> warnings,
  }) async {
    final hydrator = metadataHydrator;
    if (!anilistEnabled ||
        hydrator == null ||
        !database.settings.getBool('autoHydrateAniList', defaultValue: true)) {
      return;
    }
    try {
      await hydrator.hydrateFromAniList(
        providerId: providerId,
        externalId: externalId,
      );
    } on Object catch (error) {
      final message = redactor.redactString(error.toString());
      logger.warning(
        'Non-fatal AniList auto-hydration failed for "$externalId": $message',
      );
      warnings.add('AniList auto-hydration skipped: $message');
    }
  }
}
