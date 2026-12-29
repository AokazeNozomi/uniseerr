import 'dart:async';
import 'dart:io';
import 'dart:math';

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
final class JobWorker {
  JobWorker({
    required this.database,
    required this.dataDirectory,
    required this.extensionService,
    required this.runnerClient,
    required this.libraryService,
    required this.webhookDispatcher,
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
    this.pollInterval = const Duration(seconds: 2),
    this.baseBackoff = const Duration(seconds: 15),
    this.maxBackoff = const Duration(hours: 1),
    this.downloadPollDelay = const Duration(seconds: 20),
    this.maxPageBytes = defaultMaxPageBytes,
    this.maxPlanEntries = defaultMaxPlanEntries,
    this.maxTotalDownloadBytes = defaultMaxTotalDownloadBytes,
    this.maxPollAttempts = defaultMaxPollAttempts,
    SecretRedactor? redactor,
    Logger? logger,
    DateTime Function()? clock,
  }) : _redactor = redactor ?? SecretRedactor(),
       _clock = clock ?? DateTime.now,
       _downloadGate = ConcurrencyGate(maxConcurrentDownloads),
       _packageGate = ConcurrencyGate(maxConcurrentPackaging),
       _maxInFlightJobs =
           maxInFlightJobs ?? (maxConcurrentDownloads + maxConcurrentPackaging),
       _logger = logger ?? Logger('inkarr.worker') {
    if (_maxInFlightJobs <= 0) {
      throw ArgumentError.value(
        _maxInFlightJobs,
        'maxInFlightJobs',
        'Must be > 0.',
      );
    }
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
      isRequestInactive: _isRequestInactive,
      updateAndNotify: _updateAndNotify,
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
      clock: _clock,
      isRequestInactive: _isRequestInactive,
      updateAndNotify: _updateAndNotify,
      maybeAutoHydrateAniList: _maybeAutoHydrateAniList,
      maybeSubmitKeigoSub: _maybeSubmitKeigoSub,
    );
  }

  static const int defaultMaxPageBytes = 64 * 1024 * 1024;
  static const int defaultMaxPlanEntries = 2000;
  static const int defaultMaxTotalDownloadBytes = 8 * 1024 * 1024 * 1024;
  static const int defaultMaxPollAttempts = 180;

  final InkarrDatabase database;
  final Directory dataDirectory;
  final ExtensionService extensionService;
  final RunnerRpcClient runnerClient;
  final LibraryService libraryService;
  final WebhookDispatcher webhookDispatcher;
  final MetadataHydrator? metadataHydrator;
  final KeigoSubClient? keigoSubClient;
  final bool anilistEnabled;
  final ArchiveQuotas archiveQuotas;
  final int maxArchiveCount;
  final ConcurrencyGate _downloadGate;
  final ConcurrencyGate _packageGate;
  final int _maxInFlightJobs;
  final Duration pollInterval;
  final Duration baseBackoff;
  final Duration maxBackoff;
  final Duration downloadPollDelay;
  final int maxPageBytes;
  final int maxPlanEntries;
  final int maxTotalDownloadBytes;
  final int maxPollAttempts;
  final SecretRedactor _redactor;
  final DateTime Function() _clock;
  final Logger _logger;
  late final ExtensionFulfillmentRunner _extensionRunner;
  late final DownloadImportRunner _downloadRunner;

  Timer? _timer;
  bool _running = false;
  bool _stopping = false;
  final Set<Future<void>> _inFlight = <Future<void>>{};

  /// Starts periodic job dispatch after recovering interrupted jobs.
  void start() {
    if (_running) {
      return;
    }
    _running = true;
    _stopping = false;
    final recovery = database.jobs.recoverInterruptedJobsWithFailedRequests(
      now: _clock(),
    );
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
    late final Future<void> cleanupFuture;
    cleanupFuture = cleanupAbandonedStaging().then<void>((_) {}).whenComplete(
      () {
        _inFlight.remove(cleanupFuture);
      },
    );
    _inFlight.add(cleanupFuture);
    _timer = Timer.periodic(pollInterval, (_) {
      unawaited(processNextAvailable());
    });
  }

  /// Removes orphaned staging directories left under `.downloads/` by crashes
  /// or restarts while preserving active requests and skipping symlinks.
  Future<int> cleanupAbandonedStaging() async {
    if (_stopping) {
      return 0;
    }
    final downloadsRoot = Directory(
      path.join(dataDirectory.path, '.downloads'),
    );
    if (await FileSystemEntity.type(downloadsRoot.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return 0;
    }
    var removed = 0;
    try {
      await for (final entity in downloadsRoot.list(followLinks: false)) {
        if (_stopping) {
          break;
        }
        final type = await FileSystemEntity.type(
          entity.path,
          followLinks: false,
        );
        if (type != FileSystemEntityType.directory) continue;
        final baseName = path.basename(entity.path);
        final remoteRequestId = baseName.endsWith('-extract')
            ? baseName.substring(0, baseName.length - '-extract'.length)
            : baseName;
        final current = database.requests.findById(remoteRequestId);
        final isActive =
            current != null &&
            const {
              'queued',
              'downloading',
              'importing',
              'processing',
            }.contains(current.status);
        if (isActive || _stopping) continue;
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

  /// Stops polling and waits for currently executing jobs and startup cleanup
  /// to finish.
  Future<void> stop() async {
    _stopping = true;
    _running = false;
    _timer?.cancel();
    _timer = null;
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
    final job = database.jobs.claimNextDue(now: now ?? _clock());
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
          rescheduled = await _downloadRunner.handlePollDownload(job);
        case 'import_directory':
          await _downloadRunner.handleImportDirectory(job);
        default:
          throw ValidationError('Unsupported job type "${job.jobType}".');
      }
      if (!rescheduled) {
        final remoteRequestId = job.payload['remoteRequestId'];
        final current = remoteRequestId is String
            ? database.requests.findById(remoteRequestId)
            : null;
        if (current?.status == 'cancelled') {
          database.jobs.markCancelled(job.id);
        } else {
          final skipMarkCompleted =
              remoteRequestId is String &&
              (current == null || current.status == 'failed');
          if (!skipMarkCompleted) {
            database.jobs.markCompleted(job.id);
          }
        }
      }
    } on Object catch (error) {
      final remoteRequestId = job.payload['remoteRequestId'];
      if (remoteRequestId is String && _isRequestInactive(remoteRequestId)) {
        _logger.fine(
          'Job #${job.id} (${job.jobType}) stopped cleanly because request '
          '"$remoteRequestId" is no longer active.',
        );
        database.jobs.markCancelled(job.id);
        return;
      }
      final isTerminal = isTerminalJobError(error);
      final errorMessage = _redactor.redactString(
        error is TerminalJobError ? error.message : error.toString(),
      );
      _logger.warning(
        'Job #${job.id} (${job.jobType}) '
        '${isTerminal ? "terminated" : "failed attempt ${job.attempts}/${job.maxAttempts}"}: '
        '$errorMessage',
      );
      if (!isTerminal && job.attempts < job.maxAttempts) {
        final delay = _computeBackoff(job.attempts);
        database.jobs.reschedule(
          id: job.id,
          nextRunAt: _clock().toUtc().add(delay),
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
      final resolution = await _resolveExtensionTarget(
        remoteRequestId: remoteRequestId,
        providerId: providerId,
        request: request,
      );
      if (_isRequestInactive(remoteRequestId)) {
        return;
      }
      final resolved = resolution.match;
      if (resolved == null) {
        final matchedRelease = await _searchProwlarrFallback(
          remoteRequestId: remoteRequestId,
          request: request,
        );
        if (_isRequestInactive(remoteRequestId)) {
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
      await _extensionRunner.run(
        remoteRequestId: remoteRequestId,
        request: request,
        extension: resolved.extension,
        workTempDir: workTempDir,
        resolvedExternalId: resolved.externalId,
      );
    } finally {
      await deleteDirectoryBestEffort(workTempDir);
    }
  }

  Future<
    ({
      ({InstalledExtension extension, String externalId})? match,
      Object? transientError,
      StackTrace? transientStackTrace,
    })
  >
  _resolveExtensionTarget({
    required String remoteRequestId,
    required String providerId,
    required FulfillmentRequestPayload request,
  }) async {
    // 1. Direct provider match.
    final direct = database.extensions.getExtension(providerId);
    if (direct != null && direct.isApprovedAndMatched) {
      return (
        match: (extension: direct, externalId: request.externalId),
        transientError: null,
        transientStackTrace: null,
      );
    }

    final approved = database.extensions
        .listExtensions(status: ExtensionStatus.approved)
        .where((extension) => extension.isApprovedAndMatched)
        .toList(growable: false);
    if (approved.isEmpty) {
      return (match: null, transientError: null, transientStackTrace: null);
    }

    // 2. sourceUrl host match against approved extensions' declared allowedHosts.
    final sourceHost = _extractSourceHost(request.sourceUrl);
    if (sourceHost != null) {
      for (final extension in approved) {
        if (matchesAllowedExtensionHost(sourceHost, extension.allowedHosts)) {
          return (
            match: (extension: extension, externalId: request.externalId),
            transientError: null,
            transientStackTrace: null,
          );
        }
      }
    }

    // 3. Search-and-match across approved extensions.
    final workCode =
        extractWorkCode(request.externalId) ??
        extractWorkCode(request.sourceUrl ?? '') ??
        extractWorkCode(request.title);
    final queries = <String>[
      ?workCode,
      if (request.title.trim().isNotEmpty &&
          (workCode == null ||
              request.title.trim().toLowerCase() != workCode.toLowerCase()))
        request.title.trim(),
      if (workCode == null &&
          request.title.trim().isEmpty &&
          request.externalId.trim().isNotEmpty)
        request.externalId.trim(),
    ];
    Object? transientError;
    StackTrace? transientStackTrace;
    for (final extension in approved) {
      for (final query in queries) {
        if (_isRequestInactive(remoteRequestId)) {
          return (match: null, transientError: null, transientStackTrace: null);
        }
        try {
          final page = await extensionService.withStagedExtension(
            extension.id,
            (stagedId) => runnerClient.search(
              stagedId: stagedId,
              query: query,
              page: 1,
              limit: 20,
              settings: extension.settings,
            ),
          );
          if (_isRequestInactive(remoteRequestId)) {
            return (
              match: null,
              transientError: null,
              transientStackTrace: null,
            );
          }
          final matched = _matchCatalogItem(
            page.items,
            request: request,
            workCode: workCode,
          );
          if (matched != null) {
            return (
              match: (extension: extension, externalId: matched.externalId),
              transientError: null,
              transientStackTrace: null,
            );
          }
        } on Object catch (error, stackTrace) {
          if (_isRequestInactive(remoteRequestId)) {
            return (
              match: null,
              transientError: null,
              transientStackTrace: null,
            );
          }
          if (!isTerminalJobError(error) && error is! NotFoundError) {
            transientError ??= error;
            transientStackTrace ??= stackTrace;
          }
          _logger.warning(
            'Non-fatal extension resolution search failed on "${extension.id}": '
            '${_redactor.redactString(error.toString())}',
          );
        }
      }
    }
    return (
      match: null,
      transientError: transientError,
      transientStackTrace: transientStackTrace,
    );
  }

  Future<FulfillmentReleaseCandidate?> _searchProwlarrFallback({
    required String remoteRequestId,
    required FulfillmentRequestPayload request,
  }) async {
    final client = _downloadRunner.downloadPoller.prowlarrClient;
    if (client == null || _isRequestInactive(remoteRequestId)) {
      return null;
    }
    final workCode =
        extractWorkCode(request.externalId) ??
        extractWorkCode(request.sourceUrl ?? '') ??
        extractWorkCode(request.title);
    final query = workCode ?? request.title.trim();
    if (query.isEmpty) {
      return null;
    }
    final candidates = await client.search(
      query: query,
      categories: FulfillmentService.mangaIndexerCategories,
    );
    if (_isRequestInactive(remoteRequestId)) {
      return null;
    }
    return _matchReleaseCandidate(
      candidates,
      requestTitle: request.title,
      workCode: workCode,
    );
  }

  Future<void> _handleTranslateOnlyRequest({
    required String remoteRequestId,
    required String providerId,
    required FulfillmentRequestPayload request,
  }) async {
    final workCode =
        extractWorkCode(request.externalId) ??
        extractWorkCode(request.sourceUrl ?? '') ??
        extractWorkCode(request.title);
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
        throw TerminalJobError(_redactor.redactString(error.message));
      }
      await _updateAndNotify(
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

    const activeStatuses = <String>{
      'queued',
      'downloading',
      'importing',
      'processing',
    };
    FulfillmentRequestRecord? target;
    final rawTargetId = request.options['targetRemoteRequestId'];
    if (rawTargetId is String && rawTargetId.trim().isNotEmpty) {
      final candidate = database.requests.findById(rawTargetId.trim());
      if (candidate != null &&
          candidate.remoteRequestId != remoteRequestId &&
          activeStatuses.contains(candidate.status)) {
        target = candidate;
      }
    }
    target ??= database.requests.findActiveByMedia(
      providerId: providerId,
      externalId: request.externalId,
      excludeRemoteRequestId: remoteRequestId,
    );
    if (target != null && target.remoteRequestId != remoteRequestId) {
      database.requests.markTranslateRequested(target.remoteRequestId);
      await _updateAndNotify(
        remoteRequestId: remoteRequestId,
        status: 'completed',
        progressPercent: 100,
        stage: 'attached',
        message:
            'Translation attached to active job ${target.remoteRequestId}.',
        isAdult: request.isAdult || target.isAdult,
      );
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
      final message = _redactor.redactString(error.message);
      _logger.warning(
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
      final message = _redactor.redactString(error.toString());
      _logger.warning(
        'Non-fatal AniList auto-hydration failed for "$externalId": $message',
      );
      warnings.add('AniList auto-hydration skipped: $message');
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
    bool? isAdult,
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
      isAdult: isAdult,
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

  static String? _extractSourceHost(String? rawUrl) {
    if (rawUrl == null || rawUrl.trim().isEmpty) {
      return null;
    }
    final uri = Uri.tryParse(rawUrl.trim());
    final scheme = uri?.scheme.toLowerCase();
    if (uri == null ||
        (scheme != 'http' && scheme != 'https') ||
        uri.host.isEmpty) {
      return null;
    }
    return uri.host;
  }

  static FulfillmentCatalogItem? _matchCatalogItem(
    List<FulfillmentCatalogItem> items, {
    required FulfillmentRequestPayload request,
    required String? workCode,
  }) {
    final normalizedTitle = _normalizeTitle(request.title);
    for (final item in items) {
      if (workCode != null &&
          (item.externalId.trim().toUpperCase() == workCode ||
              extractWorkCode(item.externalId) == workCode ||
              extractWorkCode(item.title) == workCode)) {
        return item;
      }
      if (normalizedTitle.isNotEmpty &&
          _normalizeTitle(item.title) == normalizedTitle) {
        return item;
      }
    }
    return null;
  }

  static FulfillmentReleaseCandidate? _matchReleaseCandidate(
    List<FulfillmentReleaseCandidate> candidates, {
    required String requestTitle,
    required String? workCode,
  }) {
    if (workCode != null) {
      final pattern = RegExp(
        '(?<![A-Za-z0-9])${RegExp.escape(workCode)}(?![A-Za-z0-9])',
        caseSensitive: false,
      );
      for (final candidate in candidates) {
        if (pattern.hasMatch(candidate.title)) {
          return candidate;
        }
      }
      return null;
    }
    final normalizedTitle = _normalizeTitle(requestTitle);
    if (normalizedTitle.isEmpty) {
      return null;
    }
    for (final candidate in candidates) {
      if (_normalizeTitle(candidate.title) == normalizedTitle) {
        return candidate;
      }
    }
    if (normalizedTitle.length < 3) {
      return null;
    }
    final titleTokens = normalizedTitle
        .split(' ')
        .where((token) => token.isNotEmpty)
        .toList(growable: false);
    if (titleTokens.isEmpty) {
      return null;
    }
    for (final candidate in candidates) {
      final candidateTokens = _normalizeTitle(candidate.title)
          .split(' ')
          .toSet();
      if (titleTokens.every(candidateTokens.contains)) {
        return candidate;
      }
    }
    return null;
  }

  static String _normalizeTitle(String raw) => raw
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9\u3040-\u30ff\u4e00-\u9faf]+'), ' ')
      .trim();
}
