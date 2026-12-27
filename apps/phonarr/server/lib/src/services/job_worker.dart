import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/runner_rpc_client.dart';
import '../domain/phonarr_models.dart';
import '../pipeline/archive_classifier.dart';
import '../storage/phonarr_database.dart';
import 'extension_service.dart';
import 'library_promotion_service.dart';

/// Persistent SQLite-backed background worker executing fulfillment, download
/// polling, and import jobs with separate download & transcode semaphores and
/// exponential backoff retries.
final class JobWorker {
  JobWorker({
    required this.database,
    required this.dataDirectory,
    required this.extensionService,
    required this.runnerClient,
    required this.libraryPromotionService,
    required this.webhookDispatcher,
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
    this.pollInterval = const Duration(seconds: 2),
    this.baseBackoff = const Duration(seconds: 15),
    this.maxBackoff = const Duration(hours: 1),
    this.downloadPollDelay = const Duration(seconds: 20),
    this.maxDownloadBytes = defaultMaxDownloadBytes,
    this.maxPlanEntries = defaultMaxPlanEntries,
    this.maxTotalDownloadBytes = defaultMaxTotalDownloadBytes,
    this.maxPollAttempts = defaultMaxPollAttempts,
    SecretRedactor? redactor,
    Logger? logger,
  }) : _downloadGate = ConcurrencyGate(maxConcurrentDownloads),
       _transcodeGate = ConcurrencyGate(maxConcurrentTranscodes),
       _maxInFlightJobs =
           maxInFlightJobs ??
           (maxConcurrentDownloads + maxConcurrentTranscodes),
       _redactor = redactor ?? SecretRedactor(),
       _logger = logger ?? Logger('phonarr.worker') {
    if (_maxInFlightJobs <= 0) {
      throw ArgumentError.value(
        _maxInFlightJobs,
        'maxInFlightJobs',
        'Must be > 0.',
      );
    }
    _archiveSession = ArchiveExtractionSession(
      archiveExtractor: archiveExtractor,
      archiveQuotas: archiveQuotas,
      maxArchiveCount: maxArchiveCount,
    );
    _downloadPoller = ArrDownloadPoller(
      dataDirectory: dataDirectory,
      category: 'asmr',
      prowlarrClient: prowlarrClient,
      sabnzbdClient: sabnzbdClient,
      qbittorrentClient: qbittorrentClient,
      remotePathMapper: remotePathMapper,
      redactor: _redactor,
    );
  }

  static const int defaultMaxDownloadBytes = 256 * 1024 * 1024;
  static const int defaultMaxPlanEntries = 2000;
  static const int defaultMaxTotalDownloadBytes = 8 * 1024 * 1024 * 1024;
  static const int defaultMaxPollAttempts = 180;
  static const int defaultMaxArchiveCount =
      ArchiveExtractionSession.defaultMaxArchiveCount;

  final PhonarrDatabase database;
  final Directory dataDirectory;
  final ExtensionService extensionService;
  final RunnerRpcClient runnerClient;
  final LibraryPromotionService libraryPromotionService;
  final WebhookDispatcher webhookDispatcher;
  final ProwlarrClient? prowlarrClient;
  final SabnzbdClient? sabnzbdClient;
  final QbittorrentClient? qbittorrentClient;
  final RemotePathMapper? remotePathMapper;
  final ArchiveQuotas archiveQuotas;
  final int maxArchiveCount;
  final ConcurrencyGate _downloadGate;
  final ConcurrencyGate _transcodeGate;
  final int _maxInFlightJobs;
  final Duration pollInterval;
  final Duration baseBackoff;
  final Duration maxBackoff;
  final Duration downloadPollDelay;
  final int maxDownloadBytes;
  final int maxPlanEntries;
  final int maxTotalDownloadBytes;
  final int maxPollAttempts;
  final SecretRedactor _redactor;
  final Logger _logger;

  late final ArchiveExtractionSession _archiveSession;
  late final ArrDownloadPoller _downloadPoller;

  Timer? _timer;
  Future<void>? _initialCleanupFuture;
  bool _running = false;
  bool _stopping = false;
  final Set<Future<void>> _inFlight = <Future<void>>{};

  /// Starts periodic job dispatch after recovering any interrupted jobs and
  /// completing initial abandoned staging cleanup.
  void start() {
    if (_running) {
      return;
    }
    _running = true;
    _stopping = false;
    final recovery = database.jobs.recoverInterruptedJobsWithFailedRequests();
    if (recovery.recoveredCount > 0) {
      _logger.info(
        'Recovered ${recovery.recoveredCount} interrupted job(s) from prior run.',
      );
    }
    for (final failedRequest in recovery.failedRequests) {
      unawaited(
        webhookDispatcher.dispatch(
          FulfillmentWebhookEvent(
            instanceId: webhookDispatcher.instanceId,
            remoteRequestId: failedRequest.remoteRequestId,
            uniseerrRequestId: failedRequest.uniseerrRequestId,
            status: failedRequest.status,
            progressPercent: failedRequest.progressPercent,
            stage: failedRequest.stage,
            error: failedRequest.error,
            isAdult: failedRequest.isAdult,
          ),
        ),
      );
    }
    late final Future<void> startupCleanup;
    startupCleanup = _runInitialCleanupAndStartPolling();
    _initialCleanupFuture = startupCleanup;
    unawaited(
      startupCleanup.whenComplete(() {
        if (identical(_initialCleanupFuture, startupCleanup)) {
          _initialCleanupFuture = null;
        }
      }),
    );
  }

  Future<void> _runInitialCleanupAndStartPolling() async {
    try {
      await cleanupAbandonedStaging();
    } on Object catch (error) {
      _logger.warning(
        'Initial abandoned staging cleanup failed: '
        '${_redactor.redactString(error.toString())}',
      );
    }
    if (!_running || _stopping) {
      return;
    }
    _timer = Timer.periodic(pollInterval, (_) {
      unawaited(processNextAvailable());
    });
  }

  /// Removes orphaned staging directories left under `<DATA_DIR>/.downloads/`
  /// and `<ASMR_DIR>/.staging/` by crashes or restarts while preserving active
  /// requests and in-flight importer staging directories, and skipping symlinks.
  Future<int> cleanupAbandonedStaging() async {
    var removed = 0;
    removed += await _cleanupStagingRoot(
      Directory(path.join(dataDirectory.path, '.downloads')),
      stripExtractSuffix: true,
    );
    removed += await _cleanupStagingRoot(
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

  Future<int> _cleanupStagingRoot(
    Directory stagingRoot, {
    required bool stripExtractSuffix,
    bool Function(String baseName)? isActiveBasename,
  }) async {
    if (await FileSystemEntity.type(stagingRoot.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return 0;
    }
    var removed = 0;
    try {
      await for (final entity in stagingRoot.list(followLinks: false)) {
        final type = await FileSystemEntity.type(
          entity.path,
          followLinks: false,
        );
        if (type != FileSystemEntityType.directory) continue;
        final baseName = path.basename(entity.path);
        if (isActiveBasename?.call(baseName) ?? false) continue;
        final remoteRequestId =
            stripExtractSuffix && baseName.endsWith('-extract')
            ? baseName.substring(0, baseName.length - '-extract'.length)
            : baseName;
        final current = database.requests.findById(remoteRequestId);
        final isActive =
            current != null &&
            const <String>{
              'queued',
              'downloading',
              'importing',
              'processing',
            }.contains(current.status);
        if (isActive || (isActiveBasename?.call(baseName) ?? false)) continue;
        try {
          await entity.delete(recursive: true);
          removed++;
        } on FileSystemException {
          // Best-effort cleanup of abandoned staging directory.
        }
      }
    } on FileSystemException {
      // Best-effort scan of staging directory.
    }
    return removed;
  }

  /// Stops polling and waits for currently executing jobs to finish.
  Future<void> stop() async {
    _stopping = true;
    _running = false;
    _timer?.cancel();
    _timer = null;
    final initialCleanup = _initialCleanupFuture;
    if (initialCleanup != null) {
      await initialCleanup;
    }
    if (_inFlight.isNotEmpty) {
      await Future.wait(List<Future<void>>.from(_inFlight));
    }
  }

  /// Claims and executes one due job if available. Returns `true` if a job was
  /// executed.
  Future<bool> processNextAvailable({DateTime? now}) async {
    if (_stopping || _inFlight.length >= _maxInFlightJobs) {
      return false;
    }
    final job = database.jobs.claimNextDue(now: now);
    if (job == null) {
      return false;
    }
    final future = _executeJob(job);
    _inFlight.add(future);
    try {
      await future;
    } finally {
      _inFlight.remove(future);
    }
    return true;
  }

  Future<void> _executeJob(JobRecord job) async {
    try {
      var rescheduled = false;
      switch (job.jobType) {
        case 'fulfill_request':
          await _handleFulfillRequest(job);
        case 'poll_download':
          rescheduled = await _handlePollDownload(job);
        case 'import_directory':
          await _handleImportDirectory(job);
        default:
          throw ValidationError('Unsupported job type "${job.jobType}".');
      }
      if (!rescheduled) {
        final remoteRequestId = job.payload['remoteRequestId'];
        final current = remoteRequestId is String
            ? database.requests.findById(remoteRequestId)
            : null;
        if (remoteRequestId is String &&
            (current == null || current.status == 'cancelled')) {
          database.jobs.markCancelled(job.id);
        } else if (remoteRequestId is String && current!.status == 'failed') {
          database.jobs.markFailed(
            job.id,
            current.error ?? 'Request already marked failed.',
          );
        } else {
          database.jobs.markCompleted(job.id);
        }
      }
    } on Object catch (error) {
      final isTerminal = isTerminalJobError(error);
      final errorMessage = _redactor.redactString(
        error is TerminalJobError ? error.message : error.toString(),
      );
      _logger.warning(
        'Job #${job.id} (${job.jobType}) '
        '${isTerminal ? "terminated" : "failed attempt ${job.attempts}/${job.maxAttempts}"}: '
        '$errorMessage',
      );
      final remoteRequestId = job.payload['remoteRequestId'];
      if (remoteRequestId is String && _isRequestInactive(remoteRequestId)) {
        final current = database.requests.findById(remoteRequestId);
        if (current != null && current.status == 'failed') {
          database.jobs.markFailed(job.id, errorMessage);
        } else {
          database.jobs.markCancelled(job.id);
        }
        return;
      }
      if (!isTerminal && job.attempts < job.maxAttempts) {
        final delay = _computeBackoff(job.attempts);
        database.jobs.reschedule(
          id: job.id,
          nextRunAt: DateTime.now().toUtc().add(delay),
          error: errorMessage,
        );
      } else {
        database.jobs.markFailed(job.id, errorMessage);
        if (remoteRequestId is String && !_isRequestInactive(remoteRequestId)) {
          final current = database.requests.findById(remoteRequestId);
          await _updateAndNotify(
            remoteRequestId: remoteRequestId,
            status: 'failed',
            progressPercent: isTerminal ? (current?.progressPercent ?? 0) : 0,
            stage: 'failed',
            error: errorMessage,
          );
        }
      }
    }
  }

  Future<void> _handleFulfillRequest(JobRecord job) async {
    final remoteRequestId = job.payload['remoteRequestId'];
    final rawRequest = job.payload['request'];
    if (remoteRequestId is! String || rawRequest is! Map) {
      throw const ValidationError('Malformed fulfill_request job payload.');
    }
    if (_isRequestInactive(remoteRequestId)) {
      return;
    }
    final request = FulfillmentRequestPayload.fromJson(<String, Object?>{
      for (final entry in rawRequest.entries)
        if (entry.key is String) entry.key as String: entry.value,
    });
    final providerId = (request.providerId?.trim().isNotEmpty ?? false)
        ? request.providerId!.trim()
        : 'local';

    if (request.releaseOverride != null && prowlarrClient != null) {
      final grabbed = await _downloadGate.run(() async {
        if (_isRequestInactive(remoteRequestId)) {
          return false;
        }
        await _downloadPoller.grabRelease(
          guid: request.releaseOverride!.guid,
          indexerId: request.releaseOverride!.indexerId,
        );
        return true;
      });
      if (!grabbed || _isRequestInactive(remoteRequestId)) {
        return;
      }
      await _updateAndNotify(
        remoteRequestId: remoteRequestId,
        status: 'downloading',
        progressPercent: 10,
        stage: 'downloading',
        message: 'Release grabbed from Prowlarr.',
        downloadClient: 'prowlarr',
      );
      database.jobs.enqueue(
        jobType: 'poll_download',
        payload: <String, Object?>{
          'remoteRequestId': remoteRequestId,
          'request': request.toJson(),
          'downloadClient': 'prowlarr',
          'releaseTitle': request.title,
          'prowlarrGuid': request.releaseOverride!.guid,
          'pollCount': 0,
        },
        nextRunAt: DateTime.now().toUtc().add(downloadPollDelay),
        maxAttempts: 60,
      );
      return;
    }

    final workTempDir = Directory(
      path.join(dataDirectory.path, '.downloads', remoteRequestId),
    );
    try {
      final downloaded = await _downloadGate.run(() async {
        if (_isRequestInactive(remoteRequestId)) {
          return false;
        }
        await workTempDir.create(recursive: true);
        await _updateAndNotify(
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
        final extension = database.extensions.getExtension(providerId);
        if (extension == null || !extension.isApprovedAndMatched) {
          throw ForbiddenError(
            'Provider "$providerId" is not approved for execution.',
          );
        }
        final files = await _executeRunnerExtension(
          remoteRequestId: remoteRequestId,
          extension: extension,
          externalId: request.externalId,
          destinationDirectory: workTempDir,
          preferLossless: preferLossless,
        );
        if (_isRequestInactive(remoteRequestId)) {
          return false;
        }
        await _extractIfArchives(
          files,
          workTempDir,
          remoteRequestId: remoteRequestId,
        );
        return true;
      });
      if (!downloaded || _isRequestInactive(remoteRequestId)) {
        return;
      }

      await _importAndComplete(
        remoteRequestId: remoteRequestId,
        request: request,
        sourceDirectory: workTempDir,
      );
    } finally {
      await _deleteDirectoryBestEffort(workTempDir);
    }
  }

  Future<bool> _handlePollDownload(JobRecord job) async {
    final remoteRequestId = job.payload['remoteRequestId'];
    final rawRequest = job.payload['request'];
    if (remoteRequestId is! String || rawRequest is! Map) {
      throw const TerminalJobError('Malformed poll_download job payload.');
    }
    if (_isRequestInactive(remoteRequestId)) {
      return false;
    }
    final request = FulfillmentRequestPayload.fromJson(<String, Object?>{
      for (final entry in rawRequest.entries)
        if (entry.key is String) entry.key as String: entry.value,
    });
    final downloadId = job.payload['downloadId'] as String?;
    final releaseTitle = job.payload['releaseTitle'] as String?;
    final rawPollCount = job.payload['pollCount'];
    final pollCount = rawPollCount is int && rawPollCount >= 0
        ? rawPollCount
        : 0;

    final outcome = await _downloadPoller.poll(
      externalId: request.externalId,
      downloadId: downloadId,
      releaseTitle: releaseTitle,
    );
    switch (outcome) {
      case DownloadFailed(:final errorMessage):
        throw TerminalJobError(errorMessage);
      case DownloadCompleted(:final localPath):
        await _importCompletedDownload(
          remoteRequestId: remoteRequestId,
          request: request,
          localPath: localPath,
        );
        return false;
      case DownloadProgress(:final progressPercent, :final message):
        final current = database.requests.findById(remoteRequestId);
        if (ArrDownloadPoller.shouldEmitProgressUpdate(
          previousProgressPercent: current?.progressPercent,
          nextProgressPercent: progressPercent,
        )) {
          await _updateAndNotify(
            remoteRequestId: remoteRequestId,
            status: 'downloading',
            progressPercent: progressPercent,
            stage: 'downloading',
            message: message,
          );
        }
      case DownloadPending():
        break;
    }

    if (_isRequestInactive(remoteRequestId)) {
      return false;
    }
    final nextPollCount = pollCount + 1;
    if (nextPollCount >= maxPollAttempts) {
      throw TerminalJobError(
        'Download polling exceeded maximum attempts ($maxPollAttempts).',
      );
    }
    final nextPayload = Map<String, Object?>.from(job.payload)
      ..['pollCount'] = nextPollCount;
    database.jobs.rescheduleWithPayload(
      job.id,
      payload: nextPayload,
      nextRunAt: DateTime.now().toUtc().add(downloadPollDelay),
    );
    return true;
  }

  Future<void> _importCompletedDownload({
    required String remoteRequestId,
    required FulfillmentRequestPayload request,
    required String localPath,
  }) async {
    final entityType = await FileSystemEntity.type(
      localPath,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.link) {
      throw TerminalJobError(
        'Refusing to import symlinked download path "$localPath".',
      );
    }
    if (entityType == FileSystemEntityType.notFound) {
      throw TerminalJobError(
        'Completed download path "$localPath" does not exist.',
      );
    }

    final extractDir = Directory(
      resolvePathWithinRoot(
        dataDirectory,
        path.join('.downloads', '$remoteRequestId-extract'),
      ),
    );
    void assertActive() {
      if (_isRequestInactive(remoteRequestId)) {
        throw const ConflictError('Request no longer active.');
      }
    }

    if (entityType == FileSystemEntityType.file) {
      if (!ArchiveExtractionSession.isSupportedArchivePath(localPath)) {
        throw TerminalJobError(
          'Completed download file "$localPath" is not a supported archive.',
        );
      }
      await _deleteDirectoryBestEffort(extractDir);
      await extractDir.create(recursive: true);
      try {
        await _archiveSession.extractAll(
          <File>[File(localPath)],
          extractDir,
          deleteSourceArchives: false,
          assertActive: assertActive,
        );
        await _importAndComplete(
          remoteRequestId: remoteRequestId,
          request: request,
          sourceDirectory: extractDir,
        );
      } finally {
        await _deleteDirectoryBestEffort(extractDir);
      }
      return;
    }

    if (entityType != FileSystemEntityType.directory) {
      throw TerminalJobError(
        'Completed download path "$localPath" is not a file or directory.',
      );
    }

    final sourceDirectory = Directory(localPath);
    final archiveFiles = <File>[];
    final looseFiles = <File>[];
    await for (final entity in sourceDirectory.list(
      recursive: true,
      followLinks: false,
    )) {
      final type = await FileSystemEntity.type(entity.path, followLinks: false);
      if (type != FileSystemEntityType.file) {
        continue;
      }
      if (ArchiveExtractionSession.isSupportedArchivePath(entity.path)) {
        archiveFiles.add(File(entity.path));
      } else {
        looseFiles.add(File(entity.path));
      }
    }

    if (archiveFiles.isNotEmpty) {
      archiveFiles.sort((left, right) => left.path.compareTo(right.path));
      await _deleteDirectoryBestEffort(extractDir);
      await extractDir.create(recursive: true);
      try {
        for (final looseFile in looseFiles) {
          assertActive();
          final relative = path.relative(
            looseFile.path,
            from: sourceDirectory.path,
          );
          final destination = File(resolvePathWithinRoot(extractDir, relative));
          await destination.parent.create(recursive: true);
          await looseFile.copy(destination.path);
        }
        await _archiveSession.extractAll(
          archiveFiles,
          extractDir,
          deleteSourceArchives: false,
          assertActive: assertActive,
        );
        await _importAndComplete(
          remoteRequestId: remoteRequestId,
          request: request,
          sourceDirectory: extractDir,
        );
      } finally {
        await _deleteDirectoryBestEffort(extractDir);
      }
      return;
    }

    await _importAndComplete(
      remoteRequestId: remoteRequestId,
      request: request,
      sourceDirectory: sourceDirectory,
    );
  }

  Future<void> _handleImportDirectory(JobRecord job) async {
    final remoteRequestId = job.payload['remoteRequestId'];
    final sourcePath = job.payload['sourcePath'];
    final rawRequest = job.payload['request'];
    if (remoteRequestId is! String ||
        sourcePath is! String ||
        rawRequest is! Map) {
      throw const TerminalJobError('Malformed import_directory job payload.');
    }
    if (_isRequestInactive(remoteRequestId)) {
      return;
    }
    final request = FulfillmentRequestPayload.fromJson(<String, Object?>{
      for (final entry in rawRequest.entries)
        if (entry.key is String) entry.key as String: entry.value,
    });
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
    if (_isRequestInactive(remoteRequestId)) {
      return;
    }
    final effectiveLrcMode = resolveLrcMode(
      request.options['lrcMode'],
      fallback: database.settings.getDefaultLrcMode(),
    );
    await _updateAndNotify(
      remoteRequestId: remoteRequestId,
      status: 'importing',
      progressPercent: 80,
      stage: 'importing',
      message: 'Transcoding, tagging, and promoting audio library.',
    );
    final providerId = (request.providerId?.trim().isNotEmpty ?? false)
        ? request.providerId!.trim()
        : 'local';
    final workCode = extractWorkCode(request.externalId);
    void beforePublish() {
      if (_isRequestInactive(remoteRequestId)) {
        throw const ConflictError('Request no longer active.');
      }
    }

    final result = await _transcodeGate.run<AsmrImportResult?>(() async {
      if (_isRequestInactive(remoteRequestId)) {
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
          isAdult: request.options['isAdult'] == true,
          stagingId: remoteRequestId,
          beforePublish: beforePublish,
          sourceDirectory: sourceDirectory,
          sourceLanguage: request.options['sourceLanguage'] is String
              ? request.options['sourceLanguage'] as String
              : null,
          targetLanguage: request.options['targetLanguage'] is String
              ? request.options['targetLanguage'] as String
              : null,
          lrcMode: effectiveLrcMode,
        ),
      );
    });
    if (result == null || _isRequestInactive(remoteRequestId)) {
      return;
    }
    await _updateAndNotify(
      remoteRequestId: remoteRequestId,
      status: 'completed',
      progressPercent: 100,
      stage: 'completed',
      message: result.warnings.isEmpty
          ? 'Imported into ASMR library.'
          : 'Imported with warnings: ${result.warnings.join('; ')}',
      libraryExternalId: result.workRecord.externalId,
    );
  }

  Future<List<File>> _executeRunnerExtension({
    required String remoteRequestId,
    required InstalledExtension extension,
    required String externalId,
    required Directory destinationDirectory,
    required bool preferLossless,
  }) async {
    final plan = await extensionService.withStagedExtension(
      extension.id,
      (stagedId) => runnerClient.getDownloadPlan(
        stagedId: stagedId,
        externalId: externalId,
        settings: extension.settings,
      ),
    );
    return _executeRunnerDownloadPlan(
      remoteRequestId,
      extension,
      plan,
      destinationDirectory,
      preferLossless: preferLossless,
    );
  }

  Future<List<File>> _executeRunnerDownloadPlan(
    String remoteRequestId,
    InstalledExtension extension,
    DownloadPlan plan,
    Directory destinationDirectory, {
    required bool preferLossless,
  }) async {
    final downloaded = <File>[];
    var totalDownloadedBytes = 0;
    switch (plan) {
      case ArchiveDownloadPlan(:final volumes):
        if (volumes.length > maxPlanEntries) {
          throw TerminalJobError(
            'Download plan exceeded maximum entry count ($maxPlanEntries).',
          );
        }
        final seenVolumeNames = <String>{};
        for (var index = 0; index < volumes.length; index++) {
          if (_isRequestInactive(remoteRequestId)) {
            return downloaded;
          }
          final volume = volumes[index];
          final remainingBytes = maxTotalDownloadBytes - totalDownloadedBytes;
          if (remainingBytes <= 0) {
            throw TerminalJobError(
              'Download plan exceeded maximum total download size '
              '($maxTotalDownloadBytes bytes).',
            );
          }
          final perFileMaxBytes = min(maxDownloadBytes, remainingBytes);
          final baseName = sanitizeFilename(
            volume.filename,
            fallback: 'part.zip',
          );
          final safeName = seenVolumeNames.add(baseName.toLowerCase())
              ? baseName
              : '${(index + 1).toString().padLeft(3, '0')}_$baseName';
          seenVolumeNames.add(safeName.toLowerCase());
          final response = await runnerClient.fetchMedia(
            RunnerFetchMediaRequest(
              url: volume.url,
              headers: volume.headers,
              allowedHosts: extension.allowedHosts,
              maxBytes: perFileMaxBytes,
              jpProxyPolicy: extension.jpProxyPolicy,
            ),
          );
          final bytes = base64Decode(response.base64Bytes);
          if (bytes.length > remainingBytes) {
            throw TerminalJobError(
              'Download plan exceeded maximum total download size '
              '($maxTotalDownloadBytes bytes).',
            );
          }
          totalDownloadedBytes += bytes.length;
          final target = File(
            resolvePathWithinRoot(destinationDirectory, safeName),
          );
          await atomicWriteFile(target, bytes);
          downloaded.add(target);
        }
      case FileTreeDownloadPlan():
        if (plan.files.length > maxPlanEntries) {
          throw TerminalJobError(
            'Download plan exceeded maximum entry count ($maxPlanEntries).',
          );
        }
        // Pre-download lossless deduplication avoids wasting bandwidth on
        // redundant MP3/AAC/M4A mirrors when FLAC/WAV tracks exist.
        final prunedPlan = preferLossless
            ? ArchiveClassifier.pruneRedundantLossyDownloadPlan(plan)
            : plan;
        for (final entry in prunedPlan.files) {
          if (_isRequestInactive(remoteRequestId)) {
            return downloaded;
          }
          final remainingBytes = maxTotalDownloadBytes - totalDownloadedBytes;
          if (remainingBytes <= 0) {
            throw TerminalJobError(
              'Download plan exceeded maximum total download size '
              '($maxTotalDownloadBytes bytes).',
            );
          }
          final perFileMaxBytes = min(maxDownloadBytes, remainingBytes);
          final validatedRelative = ArchiveExtractor.validateEntryPath(
            entry.relativePath,
          );
          final response = await runnerClient.fetchMedia(
            RunnerFetchMediaRequest(
              url: entry.url,
              headers: entry.headers,
              allowedHosts: extension.allowedHosts,
              maxBytes: perFileMaxBytes,
              jpProxyPolicy: extension.jpProxyPolicy,
            ),
          );
          final bytes = base64Decode(response.base64Bytes);
          if (bytes.length > remainingBytes) {
            throw TerminalJobError(
              'Download plan exceeded maximum total download size '
              '($maxTotalDownloadBytes bytes).',
            );
          }
          totalDownloadedBytes += bytes.length;
          final target = File(
            resolvePathWithinRoot(destinationDirectory, validatedRelative),
          );
          await atomicWriteFile(target, bytes);
          downloaded.add(target);
        }
    }
    return downloaded;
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
      assertActive: () {
        if (_isRequestInactive(remoteRequestId)) {
          throw const ConflictError('Request no longer active.');
        }
      },
    );
  }

  Future<void> _deleteDirectoryBestEffort(Directory directory) async {
    if (await directory.exists()) {
      try {
        await directory.delete(recursive: true);
      } on FileSystemException {
        // Best-effort cleanup of temporary download/extract directory.
      }
    }
  }

  Future<void> _updateAndNotify({
    required String remoteRequestId,
    required String status,
    required double progressPercent,
    required String stage,
    String? message,
    String? error,
    String? libraryExternalId,
    String? downloadClient,
    String? downloadId,
  }) async {
    if (_isRequestInactive(remoteRequestId)) {
      return;
    }
    final safeMessage = message == null
        ? null
        : _redactor.redactString(message);
    final safeError = error == null ? null : _redactor.redactString(error);
    final updated = database.requests.updateProgress(
      remoteRequestId: remoteRequestId,
      status: status,
      progressPercent: progressPercent,
      stage: stage,
      message: safeMessage,
      error: safeError,
      libraryExternalId: libraryExternalId,
      downloadClient: downloadClient,
      downloadId: downloadId,
    );
    if (updated != null) {
      await webhookDispatcher.dispatch(
        FulfillmentWebhookEvent(
          instanceId: webhookDispatcher.instanceId,
          remoteRequestId: updated.remoteRequestId,
          uniseerrRequestId: updated.uniseerrRequestId,
          status: updated.status,
          progressPercent: updated.progressPercent,
          stage: updated.stage,
          error: updated.error == null
              ? null
              : _redactor.redactString(updated.error!),
          libraryExternalId: updated.libraryExternalId,
          isAdult: updated.isAdult,
        ),
      );
    }
  }

  bool _isRequestInactive(String remoteRequestId) {
    final current = database.requests.findById(remoteRequestId);
    return current == null ||
        current.status == 'cancelled' ||
        current.status == 'completed' ||
        current.status == 'failed';
  }

  Duration _computeBackoff(int attempts) {
    final exponent = min(attempts - 1, 10);
    final candidateMs = baseBackoff.inMilliseconds * (1 << exponent);
    return Duration(milliseconds: min(candidateMs, maxBackoff.inMilliseconds));
  }
}
