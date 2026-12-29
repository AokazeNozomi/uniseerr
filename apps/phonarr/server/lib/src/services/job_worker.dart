import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/runner_rpc_client.dart';
import '../domain/phonarr_models.dart';
import '../storage/phonarr_database.dart';
import 'completed_download_importer.dart';
import 'extension_service.dart';
import 'fulfillment_service.dart';
import 'library_promotion_service.dart';
import 'runner_download_executor.dart';

/// Persistent SQLite-backed background worker executing fulfillment, download
/// polling, and import jobs with separate download & transcode semaphores and
/// exponential backoff retries.
final class JobWorker extends ArrJobWorkerBase {
  JobWorker({
    required this.database,
    required super.dataDirectory,
    required this.extensionService,
    required this.runnerClient,
    required this.libraryPromotionService,
    required super.webhookDispatcher,
    this.prowlarrClient,
    this.sabnzbdClient,
    this.qbittorrentClient,
    this.remotePathMapper,
    ArchiveExtractor? archiveExtractor,
    this.archiveQuotas = const ArchiveQuotas(),
    this.maxArchiveCount = defaultMaxArchiveCount,
    int maxConcurrentDownloads = 2,
    int maxConcurrentTranscodes = 2,
    int? maxInFlightJobs,
    super.pollInterval = const Duration(seconds: 2),
    super.baseBackoff = const Duration(seconds: 15),
    super.maxBackoff = const Duration(hours: 1),
    super.downloadPollDelay = const Duration(seconds: 20),
    this.maxDownloadBytes = defaultMaxDownloadBytes,
    this.maxPlanEntries = defaultMaxPlanEntries,
    this.maxTotalDownloadBytes = defaultMaxTotalDownloadBytes,
    super.maxPollAttempts = defaultMaxPollAttempts,
    super.redactor,
    Logger? logger,
    super.clock,
  }) : _downloadGate = ConcurrencyGate(maxConcurrentDownloads),
       _transcodeGate = ConcurrencyGate(maxConcurrentTranscodes),
       super(
         requests: database.requests,
         jobs: database.jobs,
         maxInFlightJobs:
             maxInFlightJobs ??
             (maxConcurrentDownloads + maxConcurrentTranscodes),
         logger: logger ?? Logger('phonarr.worker'),
       ) {
    _archiveSession = ArchiveExtractionSession(
      archiveExtractor: archiveExtractor,
      archiveQuotas: archiveQuotas,
      maxArchiveCount: maxArchiveCount,
    );
    _completedImporter = CompletedDownloadImporter(
      dataDirectory: dataDirectory,
      archiveExtractor: archiveExtractor,
      archiveQuotas: archiveQuotas,
      maxArchiveCount: maxArchiveCount,
    );
    _downloadExecutor = RunnerDownloadExecutor(
      runnerClient: runnerClient,
      maxDownloadBytes: maxDownloadBytes,
      maxPlanEntries: maxPlanEntries,
      maxTotalDownloadBytes: maxTotalDownloadBytes,
    );
    _downloadPoller = ArrDownloadPoller(
      dataDirectory: dataDirectory,
      category: 'asmr',
      prowlarrClient: prowlarrClient,
      sabnzbdClient: sabnzbdClient,
      qbittorrentClient: qbittorrentClient,
      remotePathMapper: remotePathMapper,
      redactor: redactor,
    );
  }

  static const int defaultMaxDownloadBytes = 256 * 1024 * 1024;
  static const int defaultMaxPlanEntries = 2000;
  static const int defaultMaxTotalDownloadBytes = 8 * 1024 * 1024 * 1024;
  static const int defaultMaxPollAttempts = 180;
  static const int defaultMaxArchiveCount =
      ArchiveExtractionSession.defaultMaxArchiveCount;

  final PhonarrDatabase database;
  final ExtensionService extensionService;
  final RunnerRpcClient runnerClient;
  final LibraryPromotionService libraryPromotionService;
  final ProwlarrClient? prowlarrClient;
  final SabnzbdClient? sabnzbdClient;
  final QbittorrentClient? qbittorrentClient;
  final RemotePathMapper? remotePathMapper;
  final ArchiveQuotas archiveQuotas;
  final int maxArchiveCount;
  final ConcurrencyGate _downloadGate;
  final ConcurrencyGate _transcodeGate;
  final int maxDownloadBytes;
  final int maxPlanEntries;
  final int maxTotalDownloadBytes;

  late final ArchiveExtractionSession _archiveSession;
  late final CompletedDownloadImporter _completedImporter;
  late final RunnerDownloadExecutor _downloadExecutor;
  late final ArrDownloadPoller _downloadPoller;

  @override
  Future<int> cleanupAbandonedStaging() async {
    var removed = await cleanupStagingRoot(
      Directory(path.join(dataDirectory.path, '.downloads')),
      stripExtractSuffix: true,
    );
    removed += await cleanupStagingRoot(
      Directory(
        path.join(
          libraryPromotionService.asmrImporter.asmrDirectory.path,
          '.staging',
        ),
      ),
      stripExtractSuffix: false,
      isActiveBasename: (baseName) => libraryPromotionService
          .asmrImporter
          .activeStagingNames
          .contains(baseName),
    );
    return removed;
  }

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
      if (prowlarrClient == null) {
        throw const TerminalJobError(
          'Release override requires Prowlarr to be configured.',
        );
      }
      await grabMatchedRelease(
        downloadPoller: _downloadPoller,
        downloadGate: _downloadGate,
        remoteRequestId: remoteRequestId,
        request: request,
        guid: request.releaseOverride!.guid,
        indexerId: request.releaseOverride!.indexerId,
        releaseTitle: request.title,
      );
      return;
    }

    final workTempDir = Directory(
      resolvePathWithinRoot(
        dataDirectory,
        path.join('.downloads', remoteRequestId),
      ),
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
          downloadPoller: _downloadPoller,
          remoteRequestId: remoteRequestId,
          request: request,
          categories: FulfillmentService.audioIndexerCategories,
        );
        if (isRequestInactive(remoteRequestId)) {
          return;
        }
        if (matchedRelease != null) {
          await grabMatchedRelease(
            downloadPoller: _downloadPoller,
            downloadGate: _downloadGate,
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
          'Install/approve a matching extension or configure Prowlarr in Phonarr.',
        );
      }

      final downloaded = await _downloadGate.run(() async {
        if (isRequestInactive(remoteRequestId)) {
          return false;
        }
        await workTempDir.create(recursive: true);
        await updateAndNotify(
          remoteRequestId: remoteRequestId,
          status: 'downloading',
          progressPercent: 15,
          stage: 'downloading',
          message: 'Downloading release files.',
        );

        final preferLossless = database.settings.getBool(
          'preferLossless',
          defaultValue: true,
        );
        final extension = resolved.extension;
        final plan = await extensionService.withStagedExtension(
          extension.id,
          (stagedId) => runnerClient.getDownloadPlan(
            stagedId: stagedId,
            externalId: resolved.externalId,
            settings: extension.settings,
          ),
        );
        final files = await _downloadExecutor.execute(
          remoteRequestId: remoteRequestId,
          extension: extension,
          plan: plan,
          destinationDirectory: workTempDir,
          preferLossless: preferLossless,
          isRequestInactive: isRequestInactive,
        );
        if (isRequestInactive(remoteRequestId)) {
          return false;
        }
        await _extractIfArchives(
          files,
          workTempDir,
          remoteRequestId: remoteRequestId,
        );
        return true;
      });
      if (!downloaded || isRequestInactive(remoteRequestId)) {
        return;
      }

      await _importAndComplete(
        remoteRequestId: remoteRequestId,
        request: request,
        sourceDirectory: workTempDir,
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
    final existingWork = database.works.resolveWork(
      request.externalId,
      providerId: request.providerId,
    );
    if (existingWork != null) {
      if (!libraryPromotionService.keigoSubClient.isConfigured) {
        throw const TerminalJobError(
          'Translation requested, but KeigoSub is not configured.',
        );
      }
      final targetPath = resolvePathWithinRoot(
        libraryPromotionService.asmrImporter.asmrDirectory,
        existingWork.relativePath,
      );
      final effectiveLrcMode = resolveLrcMode(
        request.options['lrcMode'],
        fallback: database.settings.getDefaultLrcMode(),
      );
      await libraryPromotionService.submitWorkForTranslation(
        providerId: existingWork.providerId,
        externalId: existingWork.externalId,
        workCode: existingWork.workCode,
        targetPath: targetPath,
        title: existingWork.title,
        circle: existingWork.circle,
        voiceActors: existingWork.voiceActors,
        sourceLanguage: request.options['sourceLanguage'] is String
            ? request.options['sourceLanguage'] as String
            : null,
        targetLanguage: request.options['targetLanguage'] is String
            ? request.options['targetLanguage'] as String
            : null,
        lrcMode: effectiveLrcMode,
        rethrowAsTerminalJobError: true,
      );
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

  @override
  Future<bool> handlePollDownload(JobRecord job) => runPollDownloadJob(
    downloadPoller: _downloadPoller,
    job: job,
    onCompleted:
        ({required remoteRequestId, required request, required localPath}) =>
            _completedImporter.withPreparedDirectory(
              remoteRequestId: remoteRequestId,
              localPath: localPath,
              assertActive: () => assertRequestActive(remoteRequestId),
              onReady: (sourceDirectory) => _importAndComplete(
                remoteRequestId: remoteRequestId,
                request: request,
                sourceDirectory: sourceDirectory,
              ),
            ),
  );

  @override
  Future<void> handleImportDirectory(JobRecord job) async {
    final remoteRequestId = job.payload['remoteRequestId'];
    final sourcePath = job.payload['sourcePath'];
    final rawRequest = job.payload['request'];
    if (remoteRequestId is! String ||
        sourcePath is! String ||
        rawRequest is! Map) {
      throw const TerminalJobError('Malformed import_directory job payload.');
    }
    if (isRequestInactive(remoteRequestId)) {
      return;
    }
    final request = FulfillmentRequestPayload.fromJson(
      stringKeyMap(rawRequest),
    );
    final safePath = resolvePathWithinRoot(dataDirectory, sourcePath);
    await _importAndComplete(
      remoteRequestId: remoteRequestId,
      request: request,
      sourceDirectory: Directory(safePath),
    );
  }

  Future<void> _importAndComplete({
    required String remoteRequestId,
    required FulfillmentRequestPayload request,
    required Directory sourceDirectory,
  }) async {
    if (isRequestInactive(remoteRequestId)) {
      return;
    }
    final effectiveLrcMode = resolveLrcMode(
      request.options['lrcMode'],
      fallback: database.settings.getDefaultLrcMode(),
    );
    final isAdult = request.isAdult || request.options['isAdult'] == true;
    await updateAndNotify(
      remoteRequestId: remoteRequestId,
      status: 'importing',
      progressPercent: 80,
      stage: 'importing',
      message: 'Transcoding, tagging, and promoting audio library.',
      isAdult: isAdult,
    );
    final providerId = (request.providerId?.trim().isNotEmpty ?? false)
        ? request.providerId!.trim()
        : 'local';
    final workCode = extractRequestWorkCode(request);

    final translateNeeded =
        request.translate ||
        database.requests.isTranslateRequested(remoteRequestId);
    final result = await _transcodeGate.run<AsmrImportResult?>(() async {
      if (isRequestInactive(remoteRequestId)) {
        return null;
      }
      return libraryPromotionService.importWork(
        AsmrImportRequest(
          providerId: providerId,
          externalId: request.externalId,
          workCode: workCode,
          title: request.title,
          circle: request.creators.isNotEmpty ? request.creators.first : null,
          voiceActors: request.creators,
          tags: request.tags,
          isAdult: isAdult,
          stagingId: remoteRequestId,
          beforePublish: () => assertRequestActive(remoteRequestId),
          sourceDirectory: sourceDirectory,
          sourceLanguage: request.options['sourceLanguage'] is String
              ? request.options['sourceLanguage'] as String
              : null,
          targetLanguage: request.options['targetLanguage'] is String
              ? request.options['targetLanguage'] as String
              : null,
          lrcMode: effectiveLrcMode,
          requestTranslation: translateNeeded,
        ),
      );
    });
    if (result == null || isRequestInactive(remoteRequestId)) {
      return;
    }
    await updateAndNotify(
      remoteRequestId: remoteRequestId,
      status: 'completed',
      progressPercent: 100,
      stage: 'completed',
      message: result.warnings.isEmpty
          ? 'Imported into ASMR library.'
          : 'Imported with warnings: ${result.warnings.join('; ')}',
      libraryExternalId: result.workRecord.externalId,
      isAdult: result.workRecord.isAdult,
    );
  }

  Future<void> _extractIfArchives(
    List<File> files,
    Directory destinationDirectory, {
    required String remoteRequestId,
  }) async {
    final archiveFiles = files
        .where(
          (file) => ArchiveExtractionSession.isSupportedArchivePath(file.path),
        )
        .toList();
    if (archiveFiles.isEmpty) {
      return;
    }
    await _archiveSession.extractAll(
      archiveFiles,
      destinationDirectory,
      deleteSourceArchives: true,
      assertActive: () => assertRequestActive(remoteRequestId),
    );
  }
}
