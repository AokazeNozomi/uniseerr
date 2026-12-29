import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;

import '../../errors/domain_errors.dart';
import '../../fulfillment/fulfillment_models.dart';
import '../../fulfillment/json_readers.dart';
import '../../security/concurrency_gate.dart';
import '../../security/secret_redactor.dart';
import '../storage/arr_records.dart';
import '../storage/fulfillment_request_repository.dart';
import '../storage/job_queue_repository.dart';
import 'archive_extraction_session.dart';
import 'arr_download_poller.dart';
import 'arr_request_matching.dart';
import 'arr_runner_catalog_client.dart';
import 'host_matching.dart';
import 'webhook_dispatcher.dart';

/// Resolved approved extension target returned by
/// [ArrJobWorkerBase.resolveExtensionTarget].
typedef ResolvedExtensionTarget<TExt> = ({
  ({TExt extension, String externalId})? match,
  Object? transientError,
  StackTrace? transientStackTrace,
});

/// Shared persistent SQLite job-worker engine for Inkarr and Phonarr:
/// startup recovery with tracked webhooks, abandoned staging cleanup,
/// claim/dispatch/retry/backoff/cancellation lifecycle, cross-extension target
/// resolution, Prowlarr grab/poll fallback, and translate-only attachment.
abstract base class ArrJobWorkerBase {
  ArrJobWorkerBase({
    required this.dataDirectory,
    required this.requests,
    required this.jobs,
    required this.webhookDispatcher,
    required this.maxInFlightJobs,
    required this.pollInterval,
    required this.baseBackoff,
    required this.maxBackoff,
    required this.downloadPollDelay,
    required this.maxPollAttempts,
    SecretRedactor? redactor,
    Logger? logger,
    DateTime Function()? clock,
  }) : redactor = redactor ?? SecretRedactor(),
       logger = logger ?? Logger('arr.worker'),
       clock = clock ?? DateTime.now {
    if (maxInFlightJobs <= 0) {
      throw ArgumentError.value(
        maxInFlightJobs,
        'maxInFlightJobs',
        'Must be > 0.',
      );
    }
  }

  final Directory dataDirectory;
  final FulfillmentRequestRepository requests;
  final JobQueueRepository jobs;
  final WebhookDispatcher webhookDispatcher;
  final int maxInFlightJobs;
  final Duration pollInterval;
  final Duration baseBackoff;
  final Duration maxBackoff;
  final Duration downloadPollDelay;
  final int maxPollAttempts;
  final SecretRedactor redactor;
  final Logger logger;
  final DateTime Function() clock;

  Timer? _timer;
  Future<void>? _initialCleanupFuture;
  bool _running = false;
  bool _stopping = false;
  final Set<Future<void>> _inFlight = <Future<void>>{};

  /// Whether [stop] has been requested.
  @protected
  bool get isStopping => _stopping;

  /// Handles a `fulfill_request` job.
  @protected
  Future<void> handleFulfillRequest(JobRecord job);

  /// Handles a `poll_download` job, returning `true` when rescheduled.
  @protected
  Future<bool> handlePollDownload(JobRecord job);

  /// Handles an `import_directory` job.
  @protected
  Future<void> handleImportDirectory(JobRecord job);

  /// Starts periodic job dispatch after recovering interrupted jobs, tracking
  /// recovery webhooks in `_inFlight`, and completing initial staging cleanup.
  void start() {
    if (_running) {
      return;
    }
    _running = true;
    _stopping = false;
    final recovery = jobs.recoverInterruptedJobsWithFailedRequests(
      now: clock(),
    );
    if (recovery.recoveredCount > 0) {
      logger.info(
        'Recovered ${recovery.recoveredCount} interrupted job(s) from prior run.',
      );
    }
    for (final failedRequest in recovery.failedRequests) {
      late final Future<void> dispatchFuture;
      dispatchFuture = webhookDispatcher
          .dispatch(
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
          )
          .then<void>((_) {})
          .catchError((Object error) {
            logger.warning(
              'Startup recovery webhook dispatch failed for '
              '"${failedRequest.remoteRequestId}": '
              '${redactor.redactString(error.toString())}',
            );
          })
          .whenComplete(() {
            _inFlight.remove(dispatchFuture);
          });
      _inFlight.add(dispatchFuture);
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
      logger.warning(
        'Initial abandoned staging cleanup failed: '
        '${redactor.redactString(error.toString())}',
      );
    }
    if (!_running || _stopping) {
      return;
    }
    _timer = Timer.periodic(pollInterval, (_) {
      unawaited(processNextAvailable());
    });
  }

  /// Removes orphaned staging directories left under `<DATA_DIR>/.downloads/`.
  /// Subclasses with additional staging roots (such as Phonarr's
  /// `<ASMR_DIR>/.staging/`) override this method and call
  /// [cleanupStagingRoot].
  Future<int> cleanupAbandonedStaging() => cleanupStagingRoot(
    Directory(path.join(dataDirectory.path, '.downloads')),
    stripExtractSuffix: true,
  );

  /// Removes orphaned subdirectories inside [stagingRoot] while preserving
  /// active requests, optional [isActiveBasename] entries, and symlinks.
  @protected
  Future<int> cleanupStagingRoot(
    Directory stagingRoot, {
    required bool stripExtractSuffix,
    bool Function(String baseName)? isActiveBasename,
  }) async {
    if (_stopping ||
        await FileSystemEntity.type(stagingRoot.path, followLinks: false) !=
            FileSystemEntityType.directory) {
      return 0;
    }
    var removed = 0;
    try {
      await for (final entity in stagingRoot.list(followLinks: false)) {
        if (_stopping) {
          break;
        }
        final type = await FileSystemEntity.type(
          entity.path,
          followLinks: false,
        );
        if (type != FileSystemEntityType.directory) {
          continue;
        }
        final baseName = path.basename(entity.path);
        if (isActiveBasename?.call(baseName) ?? false) {
          continue;
        }
        final remoteRequestId =
            stripExtractSuffix && baseName.endsWith('-extract')
            ? baseName.substring(0, baseName.length - '-extract'.length)
            : baseName;
        final current = requests.findById(remoteRequestId);
        final isActive =
            current != null &&
            activeFulfillmentStatuses.contains(current.status);
        if (isActive ||
            _stopping ||
            (isActiveBasename?.call(baseName) ?? false)) {
          continue;
        }
        try {
          await entity.delete(recursive: true);
          removed += 1;
        } on FileSystemException {
          // Best-effort cleanup of abandoned staging directory.
        }
      }
    } on FileSystemException {
      // Best-effort scan of staging directory.
    }
    return removed;
  }

  /// Stops polling and awaits initial startup cleanup and all in-flight jobs
  /// and webhooks.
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

  /// Claims and executes one due job if available. Returns `true` if a job ran.
  Future<bool> processNextAvailable({DateTime? now}) async {
    if (_stopping || _inFlight.length >= maxInFlightJobs) {
      return false;
    }
    final job = jobs.claimNextDue(now: now ?? clock());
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
          await handleFulfillRequest(job);
        case 'poll_download':
          rescheduled = await handlePollDownload(job);
        case 'import_directory':
          await handleImportDirectory(job);
        default:
          throw ValidationError('Unsupported job type "${job.jobType}".');
      }
      if (!rescheduled) {
        final remoteRequestId = job.payload['remoteRequestId'];
        final current = remoteRequestId is String
            ? requests.findById(remoteRequestId)
            : null;
        if (remoteRequestId is String &&
            (current == null || current.status == 'cancelled')) {
          jobs.markCancelled(job.id);
        } else if (remoteRequestId is String && current!.status == 'failed') {
          jobs.markFailed(
            job.id,
            current.error ?? 'Request already marked failed.',
          );
        } else {
          jobs.markCompleted(job.id);
        }
      }
    } on Object catch (error) {
      final isTerminal = isTerminalJobError(error);
      final errorMessage = redactor.redactString(
        error is TerminalJobError ? error.message : error.toString(),
      );
      logger.warning(
        'Job #${job.id} (${job.jobType}) '
        '${isTerminal ? "terminated" : "failed attempt ${job.attempts}/${job.maxAttempts}"}: '
        '$errorMessage',
      );
      final remoteRequestId = job.payload['remoteRequestId'];
      if (remoteRequestId is String && isRequestInactive(remoteRequestId)) {
        final current = requests.findById(remoteRequestId);
        if (current != null && current.status == 'failed') {
          jobs.markFailed(job.id, errorMessage);
        } else {
          jobs.markCancelled(job.id);
        }
        return;
      }
      if (!isTerminal && job.attempts < job.maxAttempts) {
        final delay = computeBackoff(job.attempts);
        jobs.reschedule(
          id: job.id,
          nextRunAt: clock().toUtc().add(delay),
          error: errorMessage,
        );
      } else {
        jobs.markFailed(job.id, errorMessage);
        if (remoteRequestId is String && !isRequestInactive(remoteRequestId)) {
          final current = requests.findById(remoteRequestId);
          await updateAndNotify(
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

  /// Resolves an approved extension target by direct ID, `sourceUrl` host
  /// match, or cross-extension catalog search.
  @protected
  Future<ResolvedExtensionTarget<TExt>> resolveExtensionTarget<TExt>({
    required String remoteRequestId,
    required String providerId,
    required FulfillmentRequestPayload request,
    required TExt? Function(String id) getExtension,
    required List<TExt> Function() listApprovedExtensions,
    required bool Function(TExt extension) isApprovedAndMatched,
    required String Function(TExt extension) extensionIdOf,
    required List<String> Function(TExt extension) allowedHostsOf,
    required Future<RunnerCatalogPage> Function(TExt extension, String query)
    searchExtension,
  }) async {
    final direct = getExtension(providerId);
    if (direct != null && isApprovedAndMatched(direct)) {
      return (
        match: (extension: direct, externalId: request.externalId),
        transientError: null,
        transientStackTrace: null,
      );
    }

    final approved = listApprovedExtensions()
        .where(isApprovedAndMatched)
        .toList(growable: false);
    if (approved.isEmpty) {
      return (match: null, transientError: null, transientStackTrace: null);
    }

    final sourceHost = extractSourceHost(request.sourceUrl);
    if (sourceHost != null) {
      for (final extension in approved) {
        if (matchesAllowedExtensionHost(
          sourceHost,
          allowedHostsOf(extension),
        )) {
          return (
            match: (extension: extension, externalId: request.externalId),
            transientError: null,
            transientStackTrace: null,
          );
        }
      }
    }

    final workCode = extractRequestWorkCode(request);
    final queries = buildResolutionQueries(request, workCode);
    Object? transientError;
    StackTrace? transientStackTrace;
    for (final extension in approved) {
      final extensionId = extensionIdOf(extension);
      for (final query in queries) {
        if (isRequestInactive(remoteRequestId)) {
          return (match: null, transientError: null, transientStackTrace: null);
        }
        try {
          final page = await searchExtension(extension, query);
          if (isRequestInactive(remoteRequestId)) {
            return (
              match: null,
              transientError: null,
              transientStackTrace: null,
            );
          }
          final matched = matchCatalogItem(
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
          if (isRequestInactive(remoteRequestId)) {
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
          logger.warning(
            'Non-fatal extension resolution search failed on "$extensionId": '
            '${redactor.redactString(error.toString())}',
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

  /// Searches Prowlarr across [categories] as a fallback when no extension
  /// matches [request].
  @protected
  Future<FulfillmentReleaseCandidate?> searchProwlarrFallback({
    required ArrDownloadPoller downloadPoller,
    required String remoteRequestId,
    required FulfillmentRequestPayload request,
    required List<int> categories,
  }) async {
    final client = downloadPoller.prowlarrClient;
    if (client == null || isRequestInactive(remoteRequestId)) {
      return null;
    }
    final workCode = extractRequestWorkCode(request);
    final query = workCode ?? request.title.trim();
    if (query.isEmpty) {
      return null;
    }
    final candidates = await client.search(
      query: query,
      categories: categories,
    );
    if (isRequestInactive(remoteRequestId)) {
      return null;
    }
    return matchReleaseCandidate(
      candidates,
      requestTitle: request.title,
      workCode: workCode,
    );
  }

  /// Grabs a Prowlarr release under [downloadGate] and enqueues a
  /// `poll_download` job matching by [releaseTitle] / work code.
  @protected
  Future<void> grabMatchedRelease({
    required ArrDownloadPoller downloadPoller,
    required ConcurrencyGate downloadGate,
    required String remoteRequestId,
    required FulfillmentRequestPayload request,
    required String guid,
    required int indexerId,
    required String releaseTitle,
  }) async {
    final grabbed = await downloadGate.run(() async {
      if (isRequestInactive(remoteRequestId)) {
        return false;
      }
      await downloadPoller.grabRelease(guid: guid, indexerId: indexerId);
      return true;
    });
    if (!grabbed || isRequestInactive(remoteRequestId)) {
      return;
    }
    await updateAndNotify(
      remoteRequestId: remoteRequestId,
      status: 'downloading',
      progressPercent: 10,
      stage: 'downloading',
      message: 'Release grabbed from Prowlarr.',
      downloadClient: 'prowlarr',
    );
    if (isRequestInactive(remoteRequestId)) {
      return;
    }
    final now = clock();
    jobs.enqueue(
      jobType: 'poll_download',
      payload: <String, Object?>{
        'remoteRequestId': remoteRequestId,
        'request': request.toJson(),
        'downloadClient': 'prowlarr',
        'releaseTitle': releaseTitle,
        'pollCount': 0,
      },
      nextRunAt: now.toUtc().add(downloadPollDelay),
      now: now,
      maxAttempts: 60,
    );
  }

  /// Executes one shared `poll_download` cycle, delegating completed local
  /// paths to [onCompleted]. Returns `true` when rescheduled.
  @protected
  Future<bool> runPollDownloadJob({
    required ArrDownloadPoller downloadPoller,
    required JobRecord job,
    required Future<void> Function({
      required String remoteRequestId,
      required FulfillmentRequestPayload request,
      required String localPath,
    })
    onCompleted,
  }) async {
    final remoteRequestId = job.payload['remoteRequestId'];
    final rawRequest = job.payload['request'];
    if (remoteRequestId is! String || rawRequest is! Map) {
      throw const TerminalJobError('Malformed poll_download job payload.');
    }
    if (isRequestInactive(remoteRequestId)) {
      return false;
    }
    final request = FulfillmentRequestPayload.fromJson(
      stringKeyMap(rawRequest),
    );
    final downloadId = job.payload['downloadId'] as String?;
    final releaseTitle = job.payload['releaseTitle'] as String?;
    final rawPollCount = job.payload['pollCount'];
    final pollCount = rawPollCount is int && rawPollCount >= 0
        ? rawPollCount
        : 0;

    final outcome = await downloadPoller.poll(
      externalId: request.externalId,
      downloadId: downloadId,
      releaseTitle: releaseTitle,
    );
    switch (outcome) {
      case DownloadCompleted(:final localPath):
        await onCompleted(
          remoteRequestId: remoteRequestId,
          request: request,
          localPath: localPath,
        );
        return false;
      case DownloadFailed(:final errorMessage):
        throw TerminalJobError(errorMessage);
      case DownloadProgress(:final progressPercent, :final message):
        final current = requests.findById(remoteRequestId);
        if (ArrDownloadPoller.shouldEmitProgressUpdate(
          previousProgressPercent: current?.progressPercent,
          nextProgressPercent: progressPercent,
        )) {
          await updateAndNotify(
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

    if (isRequestInactive(remoteRequestId)) {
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
    jobs.rescheduleWithPayload(
      job.id,
      payload: nextPayload,
      nextRunAt: clock().toUtc().add(downloadPollDelay),
    );
    return true;
  }

  /// Attaches a `translateOnly` request to a matching active request when the
  /// work is not yet promoted to the library. Returns `true` when attached.
  @protected
  Future<bool> tryAttachTranslateToActiveRequest({
    required String remoteRequestId,
    required String providerId,
    required FulfillmentRequestPayload request,
  }) async {
    FulfillmentRequestRecord? target;
    final rawTargetId = request.options['targetRemoteRequestId'];
    if (rawTargetId is String && rawTargetId.trim().isNotEmpty) {
      final candidate = requests.findById(rawTargetId.trim());
      if (candidate != null &&
          candidate.remoteRequestId != remoteRequestId &&
          activeFulfillmentStatuses.contains(candidate.status)) {
        target = candidate;
      }
    }
    target ??= requests.findActiveByMedia(
      providerId: providerId,
      externalId: request.externalId,
      excludeRemoteRequestId: remoteRequestId,
    );
    if (target == null || target.remoteRequestId == remoteRequestId) {
      return false;
    }
    requests.markTranslateRequested(target.remoteRequestId);
    await updateAndNotify(
      remoteRequestId: remoteRequestId,
      status: 'completed',
      progressPercent: 100,
      stage: 'attached',
      message: 'Translation attached to active job ${target.remoteRequestId}.',
      isAdult: request.isAdult || target.isAdult,
    );
    return true;
  }

  /// Updates request progress in SQLite and dispatches a redacted webhook when
  /// the request is still active.
  @protected
  Future<void> updateAndNotify({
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
    if (isRequestInactive(remoteRequestId)) {
      return;
    }
    final safeMessage = message == null ? null : redactor.redactString(message);
    final safeError = error == null ? null : redactor.redactString(error);
    final updated = requests.updateProgress(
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
              : redactor.redactString(updated.error!),
          libraryExternalId: updated.libraryExternalId,
          isAdult: updated.isAdult,
        ),
      );
    }
  }

  /// Returns `true` when [remoteRequestId] is missing or terminal.
  @protected
  bool isRequestInactive(String remoteRequestId) {
    final current = requests.findById(remoteRequestId);
    return current == null ||
        current.status == 'cancelled' ||
        current.status == 'completed' ||
        current.status == 'failed';
  }

  /// Throws [ConflictError] when [remoteRequestId] is no longer active.
  @protected
  void assertRequestActive(String remoteRequestId) {
    if (isRequestInactive(remoteRequestId)) {
      throw const ConflictError('Request no longer active.');
    }
  }

  /// Computes capped exponential backoff for retry attempt [attempts].
  @protected
  Duration computeBackoff(int attempts) {
    final exponent = min(attempts - 1, 10);
    final candidateMs = baseBackoff.inMilliseconds * (1 << exponent);
    return Duration(milliseconds: min(candidateMs, maxBackoff.inMilliseconds));
  }
}
