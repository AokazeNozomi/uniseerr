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
    if (request.releaseOverride != null) {
      await _downloadRunner.grabReleaseOverride(
        remoteRequestId: remoteRequestId,
        request: request,
      );
      return;
    }

    final providerId = (request.providerId?.trim().isNotEmpty ?? false)
        ? request.providerId!.trim()
        : 'local';
    final workTempDir = Directory(
      path.join(dataDirectory.path, '.downloads', remoteRequestId),
    );
    try {
      final extension = database.extensions.getExtension(providerId);
      if (extension == null || !extension.isApprovedAndMatched) {
        throw ForbiddenError(
          'Provider "$providerId" is not approved for execution.',
        );
      }
      await _extensionRunner.run(
        remoteRequestId: remoteRequestId,
        request: request,
        extension: extension,
        workTempDir: workTempDir,
      );
    } finally {
      await deleteDirectoryBestEffort(workTempDir);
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
