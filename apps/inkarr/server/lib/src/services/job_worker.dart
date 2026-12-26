import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/komga_notifier.dart';
import '../clients/runner_rpc_client.dart';

import '../pipeline/cbz_packager.dart';

import '../pipeline/metadata_hydrator.dart';
import '../storage/inkarr_database.dart';
import '../storage/inkarr_models.dart';
import 'extension_service.dart';

final class _TerminalJobError implements Exception {
  const _TerminalJobError(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Persistent SQLite-backed background worker executing manga/doujinshi
/// fulfillment, Prowlarr download polling, cumulative multi-archive extraction,
/// CBZ packaging, Komga scan notification, and signed webhook dispatch.
final class JobWorker {
  JobWorker({
    required this.database,
    required this.dataDirectory,
    required this.extensionService,
    required this.runnerClient,
    required this.providerSession,
    required this.cbzPackager,
    required this.komgaNotifier,
    required this.webhookDispatcher,
    this.metadataHydrator,
    this.anilistEnabled = true,
    this.prowlarrClient,
    this.sabnzbdClient,
    this.qbittorrentClient,
    this.remotePathMapper,
    ArchiveExtractor? archiveExtractor,
    this.archiveQuotas = const ArchiveQuotas(),
    this.maxArchiveCount = defaultMaxArchiveCount,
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
  }) : _archiveExtractor = archiveExtractor ?? const ArchiveExtractor(),
       _downloadGate = ConcurrencyGate(maxConcurrentDownloads),
       _packageGate = ConcurrencyGate(maxConcurrentPackaging),
       _maxInFlightJobs =
           maxInFlightJobs ?? (maxConcurrentDownloads + maxConcurrentPackaging),
       _redactor = redactor ?? SecretRedactor(),
       _logger = logger ?? Logger('inkarr.worker') {
    if (_maxInFlightJobs <= 0) {
      throw ArgumentError.value(
        _maxInFlightJobs,
        'maxInFlightJobs',
        'Must be > 0.',
      );
    }
  }

  static const int defaultMaxPageBytes = 64 * 1024 * 1024;
  static const int defaultMaxPlanEntries = 2000;
  static const int defaultMaxTotalDownloadBytes = 8 * 1024 * 1024 * 1024;
  static const int defaultMaxPollAttempts = 180;
  static const int defaultMaxArchiveCount = 32;
  static const List<String> _supportedArchiveExtensions = <String>[
    '.cbz',
    '.zip',
    '.7z',
    '.rar',
    '.tar',
    '.tar.gz',
    '.tgz',
    '.tar.bz2',
    '.tar.xz',
  ];

  final InkarrDatabase database;
  final Directory dataDirectory;
  final ExtensionService extensionService;
  final RunnerRpcClient runnerClient;
  final ProviderSession providerSession;
  final CbzPackager cbzPackager;
  final KomgaNotifier komgaNotifier;
  final WebhookDispatcher webhookDispatcher;
  final MetadataHydrator? metadataHydrator;
  final bool anilistEnabled;
  final ProwlarrClient? prowlarrClient;
  final SabnzbdClient? sabnzbdClient;
  final QbittorrentClient? qbittorrentClient;
  final RemotePathMapper? remotePathMapper;
  final ArchiveExtractor _archiveExtractor;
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
  final Logger _logger;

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
    unawaited(cleanupAbandonedStaging());
    _timer = Timer.periodic(pollInterval, (_) {
      unawaited(processNextAvailable());
    });
  }

  /// Removes orphaned staging directories left under `.downloads/` by crashes
  /// or restarts while preserving active requests and skipping symlinks.
  Future<int> cleanupAbandonedStaging() async {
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
        if (isActive) continue;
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
      final isTerminal =
          error is _TerminalJobError ||
          error is UnauthorizedError ||
          error is ForbiddenError ||
          error is ConflictError;
      final errorMessage = _redactor.redactString(
        error is _TerminalJobError ? error.message : error.toString(),
      );
      _logger.warning(
        'Job #${job.id} (${job.jobType}) '
        '${isTerminal ? "terminated" : "failed attempt ${job.attempts}/${job.maxAttempts}"}: '
        '$errorMessage',
      );
      final remoteRequestId = job.payload['remoteRequestId'];
      if (remoteRequestId is String && _isRequestInactive(remoteRequestId)) {
        database.jobs.markCancelled(job.id);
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
    final request = FulfillmentRequestPayload.fromJson(
      _stringKeyMap(rawRequest),
    );
    final providerId = (request.providerId?.trim().isNotEmpty ?? false)
        ? request.providerId!.trim()
        : await ProviderExtension.defaultStore() ?? 'local';

    if (request.releaseOverride != null && prowlarrClient != null) {
      final grabbed = await _downloadGate.run(() async {
        if (_isRequestInactive(remoteRequestId)) {
          return false;
        }
        await prowlarrClient!.grabRelease(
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
      // Never store Prowlarr's guid as downloadId; match via releaseTitle / work code.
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
    final checkSession = request.requestedByUserId == null
        ? null
        : providerSession.publicationGuard(
            request.requestedByUserId!,
            providerId,
          );
    void beforePublish() {
      checkSession?.call();
      if (_isRequestInactive(remoteRequestId)) {
        throw const ConflictError('Request no longer active.');
      }
    }

    try {
      if ((await ProviderExtension.stores()).containsKey(providerId)) {
        if (request.requestedByUserId == null) {
          throw const ForbiddenError(
            'Purchased downloads require a user session.',
          );
        }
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
            message: 'Downloading purchased archive.',
          );
          final files = await providerSession.download(
            request.requestedByUserId!,
            providerId,
            request.externalId,
            workTempDir,
          );
          await _extractIfArchives(files, workTempDir);
          return true;
        });
        if (!downloaded || _isRequestInactive(remoteRequestId)) {
          return;
        }
        await _packageAndComplete(
          beforePublish: beforePublish,
          remoteRequestId: remoteRequestId,
          request: request,
          sourceDirectory: workTempDir,
          isOneshot: true,
        );
        return;
      }

      final extension = database.extensions.getExtension(providerId);
      if (extension == null || !extension.isApprovedAndMatched) {
        throw ForbiddenError(
          'Provider "$providerId" is not approved for execution.',
        );
      }
      await _fulfillFromRunnerExtension(
        remoteRequestId: remoteRequestId,
        request: request,
        extension: extension,
        workTempDir: workTempDir,
      );
    } finally {
      await _deleteDirectoryBestEffort(workTempDir);
    }
  }

  Future<void> _fulfillFromRunnerExtension({
    required String remoteRequestId,
    required FulfillmentRequestPayload request,
    required InstalledExtension extension,
    required Directory workTempDir,
  }) async {
    final detailResult = await extensionService.withStagedExtension(
      extension.id,
      (stagedId) => runnerClient.getItem(
        stagedId: stagedId,
        externalId: request.externalId,
        settings: extension.settings,
      ),
    );
    if (_isRequestInactive(remoteRequestId)) {
      return;
    }

    final requestedChapterId = request.options['chapterId'] is String
        ? (request.options['chapterId'] as String).trim()
        : null;
    final chapters = requestedChapterId != null && requestedChapterId.isNotEmpty
        ? detailResult.chapters
              .where((chapter) => chapter.chapterId == requestedChapterId)
              .toList(growable: false)
        : (List<RunnerChapterEntry>.from(detailResult.chapters)..sort(
            (left, right) => left.sourceOrder.compareTo(right.sourceOrder),
          ));
    if (chapters.isEmpty) {
      throw _TerminalJobError(
        'No chapters found for "${request.externalId}" on "${extension.id}".',
      );
    }

    final explicitOneshot = request.options['isOneshot'];
    final isOneshot = explicitOneshot is bool
        ? explicitOneshot
        : chapters.length == 1;
    final isAdult =
        request.options['isAdult'] == true ||
        detailResult.detail.contentRating.toLowerCase() == 'nsfw' ||
        detailResult.detail.contentRating.toLowerCase() == 'explicit';

    var totalBytesDownloaded = 0;
    final warnings = <String>[];

    for (var chapterIndex = 0; chapterIndex < chapters.length; chapterIndex++) {
      if (_isRequestInactive(remoteRequestId)) {
        return;
      }
      final chapter = chapters[chapterIndex];
      final chapterDir = Directory(
        resolvePathWithinRoot(
          workTempDir,
          'chapter_${chapterIndex.toString().padLeft(4, '0')}',
        ),
      );
      await chapterDir.create(recursive: true);

      try {
        final progress = 15 + ((chapterIndex / chapters.length) * 65);
        await _updateAndNotify(
          remoteRequestId: remoteRequestId,
          status: 'downloading',
          progressPercent: progress,
          stage: 'downloading',
          message:
              'Fetching chapter ${chapterIndex + 1} of ${chapters.length}.',
        );
        if (_isRequestInactive(remoteRequestId)) {
          return;
        }

        final pages = await _downloadGate.run(() async {
          final chapterPages = await extensionService.withStagedExtension(
            extension.id,
            (stagedId) => runnerClient.getPages(
              stagedId: stagedId,
              externalId: request.externalId,
              chapterId: chapter.chapterId,
              chapterTitle: chapter.title,
              chapterUrl: chapter.url,
              itemContext: detailResult.context,
              chapterContext: chapter.context,
              settings: extension.settings,
            ),
          );
          if (chapterPages.length > maxPlanEntries) {
            throw _TerminalJobError(
              'Chapter page count exceeded limit ($maxPlanEntries).',
            );
          }
          chapterPages.sort((left, right) => left.index.compareTo(right.index));

          final width = max(4, chapterPages.length.toString().length);
          var savedPages = 0;
          for (
            var pageIndex = 0;
            pageIndex < chapterPages.length;
            pageIndex++
          ) {
            if (_isRequestInactive(remoteRequestId)) {
              return savedPages;
            }
            final page = chapterPages[pageIndex];
            final remainingBytes = maxTotalDownloadBytes - totalBytesDownloaded;
            if (remainingBytes <= 0) {
              throw _TerminalJobError(
                'Download exceeded total byte budget ($maxTotalDownloadBytes bytes).',
              );
            }
            final perPageLimit = min(maxPageBytes, remainingBytes);
            final List<int> bytes;
            if (page.base64Data != null && page.base64Data!.isNotEmpty) {
              try {
                bytes = base64Decode(page.base64Data!);
              } on FormatException {
                throw _TerminalJobError(
                  'Extension returned invalid base64 page payload.',
                );
              }
              if (bytes.length > perPageLimit) {
                throw _TerminalJobError(
                  'Inline page exceeded size limit ($perPageLimit bytes).',
                );
              }
            } else if (page.imageUrl != null && page.imageUrl!.isNotEmpty) {
              final validatedUri = validateStrictPublicHttpUrl(page.imageUrl!);
              if (validatedUri == null) {
                throw _TerminalJobError(
                  'Blocked non-public page URL returned by extension.',
                );
              }
              final fetched = await runnerClient.fetchMedia(
                RunnerFetchMediaRequest(
                  url: validatedUri.toString(),
                  headers: page.headers,
                  allowedHosts: <String>[validatedUri.host],
                  maxBytes: perPageLimit,
                  requireRasterImage: true,
                ),
              );
              bytes = base64Decode(fetched.base64Bytes);
            } else {
              warnings.add('Skipped non-image page ${page.index}.');
              continue;
            }

            if (bytes.length > remainingBytes) {
              throw _TerminalJobError(
                'Download exceeded total byte budget ($maxTotalDownloadBytes bytes).',
              );
            }
            final detected = detectRasterImage(bytes);
            if (detected == null) {
              throw _TerminalJobError(
                'Page ${page.index} failed raster image magic-byte verification.',
              );
            }
            totalBytesDownloaded += bytes.length;
            savedPages += 1;
            final pageFile = File(
              resolvePathWithinRoot(
                chapterDir,
                '${savedPages.toString().padLeft(width, '0')}${detected.extension}',
              ),
            );
            await atomicWriteFile(pageFile, bytes);
          }
          return savedPages;
        });

        if (_isRequestInactive(remoteRequestId)) {
          return;
        }
        if (pages == 0) {
          throw _TerminalJobError(
            'Chapter "${chapter.chapterId}" yielded zero valid raster pages.',
          );
        }

        final baseTitle = chapter.title?.trim() ?? '';
        final chapterLabel = _buildUniqueChapterLabel(
          baseTitle: baseTitle,
          chapterNumber: chapter.chapterNumber,
          volumeNumber: chapter.volumeNumber,
          chapterIndex: chapterIndex,
          isMultiChapter: chapters.length > 1,
        );
        void beforePublish() {
          if (_isRequestInactive(remoteRequestId)) {
            throw const ConflictError('Request no longer active.');
          }
        }

        final result = await _packageGate.run<CbzPackageResult?>(() async {
          if (_isRequestInactive(remoteRequestId)) {
            return null;
          }
          try {
            return await cbzPackager.packageDirectory(
              CbzPackageRequest(
                providerId: extension.id,
                externalId: request.externalId,
                title: detailResult.detail.title.isNotEmpty
                    ? detailResult.detail.title
                    : request.title,
                subtitle: detailResult.detail.subtitle,
                series: detailResult.detail.title.isNotEmpty
                    ? detailResult.detail.title
                    : request.title,
                chapterLabel: chapterLabel,
                chapterNumber: chapter.chapterNumber?.toString(),
                volumeNumber: chapter.volumeNumber?.toInt(),
                canonicalIds: <String, String>{
                  extension.id: request.externalId,
                },
                authors: detailResult.detail.creators.isNotEmpty
                    ? detailResult.detail.creators
                    : request.creators,
                tags: detailResult.detail.tags.isNotEmpty
                    ? detailResult.detail.tags
                    : request.tags,
                language: chapter.language ?? detailResult.detail.language,
                summary: detailResult.detail.description,
                webUrl: validateStrictPublicHttpUrl(
                  detailResult.detail.canonicalUrl ?? '',
                )?.toString(),
                isAdult: isAdult,
                isOneshot: isOneshot,
                beforePublish: beforePublish,
                sourceDirectory: chapterDir,
              ),
            );
          } on ValidationError catch (error) {
            throw _TerminalJobError(error.message);
          } on ForbiddenError catch (error) {
            throw _TerminalJobError(error.message);
          }
        });
        if (result != null) {
          warnings.addAll(result.warnings);
        }
      } finally {
        await _deleteDirectoryBestEffort(chapterDir);
      }
    }

    if (_isRequestInactive(remoteRequestId)) {
      return;
    }
    await _maybeAutoHydrateAniList(request.externalId, warnings);
    if (_isRequestInactive(remoteRequestId)) {
      return;
    }
    await _updateAndNotify(
      remoteRequestId: remoteRequestId,
      status: 'completed',
      progressPercent: 100,
      stage: 'completed',
      message: warnings.isEmpty
          ? 'Packaged into CBZ library.'
          : 'Packaged with warnings: ${warnings.join('; ')}',
      libraryExternalId: request.externalId,
    );
  }

  Future<bool> _handlePollDownload(JobRecord job) async {
    final remoteRequestId = job.payload['remoteRequestId'];
    final rawRequest = job.payload['request'];
    if (remoteRequestId is! String || rawRequest is! Map) {
      throw const _TerminalJobError('Malformed poll_download job payload.');
    }
    if (_isRequestInactive(remoteRequestId)) {
      return false;
    }
    final request = FulfillmentRequestPayload.fromJson(
      _stringKeyMap(rawRequest),
    );
    final downloadId = job.payload['downloadId'] as String?;
    final releaseTitle = job.payload['releaseTitle'] as String?;
    final candidateCodes = <String>{};
    if (downloadId == null || downloadId.trim().isEmpty) {
      for (final source in [request.externalId, releaseTitle]) {
        if (source == null || source.isEmpty) continue;
        final identity = await ProviderExtension.identify(source);
        if (identity != null && identity.externalId.isNotEmpty) {
          candidateCodes.add(identity.externalId);
        }
      }
    }
    final rawPollCount = job.payload['pollCount'];
    final pollCount = rawPollCount is int && rawPollCount >= 0
        ? rawPollCount
        : 0;

    final sab = sabnzbdClient;
    if (sab != null) {
      final history = await sab.getHistory(category: 'manga', limit: 50);
      for (final item in history) {
        final matches = _matchesDownload(
          itemId: item.nzoId,
          itemName: item.name,
          downloadId: downloadId,
          externalId: request.externalId,
          releaseTitle: releaseTitle,
          candidateCodes: candidateCodes,
        );
        if (!matches) {
          continue;
        }
        if (item.status.toLowerCase() == 'failed') {
          throw UpstreamError(
            'SABnzbd download failed: '
            '${_redactor.redactString(item.failMessage ?? "unknown error")}',
          );
        }
        if (item.status.toLowerCase() == 'completed' &&
            item.storagePath != null) {
          final localPath = mapRemoteStoragePath('sabnzbd', item.storagePath!);
          await _importCompletedDownload(
            remoteRequestId: remoteRequestId,
            request: request,
            localPath: localPath,
          );
          return false;
        }
      }
    }

    final qb = qbittorrentClient;
    if (qb != null) {
      final torrents = await qb.listTorrents(category: 'manga');
      for (final item in torrents) {
        final matches = _matchesDownload(
          itemId: item.hash,
          itemName: item.name,
          downloadId: downloadId,
          externalId: request.externalId,
          releaseTitle: releaseTitle,
          candidateCodes: candidateCodes,
        );
        if (!matches) {
          continue;
        }
        if (item.progressPercent >= 100 && item.contentPath.isNotEmpty) {
          final localPath = mapRemoteStoragePath(
            'qbittorrent',
            item.contentPath,
          );
          await _importCompletedDownload(
            remoteRequestId: remoteRequestId,
            request: request,
            localPath: localPath,
          );
          return false;
        }
        await _updateAndNotify(
          remoteRequestId: remoteRequestId,
          status: 'downloading',
          progressPercent: 10 + (item.progressPercent * 0.6),
          stage: 'downloading',
          message: 'Downloading via qBittorrent.',
        );
        break;
      }
    }

    if (_isRequestInactive(remoteRequestId)) {
      return false;
    }
    final nextPollCount = pollCount + 1;
    if (nextPollCount >= maxPollAttempts) {
      throw _TerminalJobError(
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
    final entityType = FileSystemEntity.typeSync(localPath, followLinks: false);
    if (entityType == FileSystemEntityType.link) {
      throw _TerminalJobError(
        'Refusing to import symlinked download path "$localPath".',
      );
    }
    if (entityType == FileSystemEntityType.notFound) {
      throw _TerminalJobError(
        'Completed download path "$localPath" does not exist.',
      );
    }

    final extractDir = Directory(
      resolvePathWithinRoot(
        dataDirectory,
        path.join('.downloads', '$remoteRequestId-extract'),
      ),
    );

    if (entityType == FileSystemEntityType.file) {
      final lower = localPath.toLowerCase();
      if (!_isSupportedArchivePath(lower)) {
        throw _TerminalJobError(
          'Completed download file "$localPath" is not a supported archive.',
        );
      }
      await _deleteDirectoryBestEffort(extractDir);
      await extractDir.create(recursive: true);
      try {
        await extractArchivesWithQuotas(
          <File>[File(localPath)],
          extractDir,
          deleteSourceArchives: false,
        );
        await _packageAndComplete(
          remoteRequestId: remoteRequestId,
          request: request,
          sourceDirectory: extractDir,
          isOneshot: request.options['isOneshot'] != false,
        );
      } finally {
        await _deleteDirectoryBestEffort(extractDir);
      }
      return;
    }

    if (entityType != FileSystemEntityType.directory) {
      throw _TerminalJobError(
        'Completed download path "$localPath" is not a file or directory.',
      );
    }

    final sourceDirectory = Directory(localPath);
    final archiveFiles = <File>[];
    await for (final entity in sourceDirectory.list(
      recursive: true,
      followLinks: false,
    )) {
      final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
      if (type != FileSystemEntityType.file) {
        continue;
      }
      final lower = entity.path.toLowerCase();
      if (_isSupportedArchivePath(lower)) {
        archiveFiles.add(File(entity.path));
      }
    }

    if (archiveFiles.isNotEmpty) {
      archiveFiles.sort((left, right) => left.path.compareTo(right.path));
      await _deleteDirectoryBestEffort(extractDir);
      await extractDir.create(recursive: true);
      try {
        await extractArchivesWithQuotas(
          archiveFiles,
          extractDir,
          deleteSourceArchives: false,
        );
        await _packageAndComplete(
          remoteRequestId: remoteRequestId,
          request: request,
          sourceDirectory: extractDir,
          isOneshot: request.options['isOneshot'] != false,
        );
      } finally {
        await _deleteDirectoryBestEffort(extractDir);
      }
      return;
    }

    await _packageAndComplete(
      remoteRequestId: remoteRequestId,
      request: request,
      sourceDirectory: sourceDirectory,
      isOneshot: request.options['isOneshot'] != false,
    );
  }

  Future<void> _handleImportDirectory(JobRecord job) async {
    final remoteRequestId = job.payload['remoteRequestId'];
    final sourcePath = job.payload['sourcePath'];
    final rawRequest = job.payload['request'];
    if (remoteRequestId is! String ||
        sourcePath is! String ||
        rawRequest is! Map) {
      throw const _TerminalJobError('Malformed import_directory job payload.');
    }
    if (_isRequestInactive(remoteRequestId)) {
      return;
    }
    final request = FulfillmentRequestPayload.fromJson(
      _stringKeyMap(rawRequest),
    );
    final safePath = resolvePathWithinRoot(dataDirectory, sourcePath);
    await _packageAndComplete(
      beforePublish: () {
        if (_isRequestInactive(remoteRequestId)) {
          throw const ConflictError('Request no longer active.');
        }
      },
      remoteRequestId: remoteRequestId,
      request: request,
      sourceDirectory: Directory(safePath),
      isOneshot: request.options['isOneshot'] != false,
    );
  }

  Future<void> _packageAndComplete({
    void Function()? beforePublish,
    required String remoteRequestId,
    required FulfillmentRequestPayload request,
    required Directory sourceDirectory,
    required bool isOneshot,
  }) async {
    if (_isRequestInactive(remoteRequestId)) {
      return;
    }
    await _updateAndNotify(
      remoteRequestId: remoteRequestId,
      status: 'importing',
      progressPercent: 80,
      stage: 'importing',
      message:
          'Validating raster pages, building CBZ, and injecting ComicInfo.xml.',
    );
    final providerId = (request.providerId?.trim().isNotEmpty ?? false)
        ? request.providerId!.trim()
        : await ProviderExtension.defaultStore() ?? 'local';
    final result = await _packageGate.run<CbzPackageResult?>(() async {
      if (_isRequestInactive(remoteRequestId)) {
        return null;
      }
      try {
        return await cbzPackager.packageDirectory(
          CbzPackageRequest(
            providerId: providerId,
            externalId: request.externalId,
            title: request.title,
            series: request.title,
            canonicalIds: <String, String>{providerId: request.externalId},
            authors: request.creators,
            tags: request.tags,
            isAdult: request.options['isAdult'] == true,
            isOneshot: isOneshot,
            beforePublish: beforePublish,
            sourceDirectory: sourceDirectory,
          ),
        );
      } on ValidationError catch (error) {
        throw _TerminalJobError(error.message);
      } on ForbiddenError catch (error) {
        throw _TerminalJobError(error.message);
      }
    });
    if (result == null || _isRequestInactive(remoteRequestId)) {
      return;
    }
    final warnings = List<String>.from(result.warnings);
    await _maybeAutoHydrateAniList(result.workRecord.externalId, warnings);
    if (_isRequestInactive(remoteRequestId)) {
      return;
    }
    await _updateAndNotify(
      remoteRequestId: remoteRequestId,
      status: 'completed',
      progressPercent: 100,
      stage: 'completed',
      message: warnings.isEmpty
          ? 'Packaged into CBZ library.'
          : 'Packaged with warnings: ${warnings.join('; ')}',
      libraryExternalId: result.workRecord.externalId,
    );
  }

  Future<void> _maybeAutoHydrateAniList(
    String externalId,
    List<String> warnings,
  ) async {
    final hydrator = metadataHydrator;
    if (!anilistEnabled ||
        hydrator == null ||
        !database.settings.getBool('autoHydrateAniList', defaultValue: true)) {
      return;
    }
    try {
      await hydrator.hydrateFromAniList(externalId: externalId);
    } on Object catch (error) {
      final message = _redactor.redactString(error.toString());
      _logger.warning(
        'Non-fatal AniList auto-hydration failed for "$externalId": $message',
      );
      warnings.add('AniList auto-hydration skipped: $message');
    }
  }

  Future<void> _extractIfArchives(
    List<File> files,
    Directory destinationDirectory,
  ) async {
    final archiveFiles = files
        .where((file) => _isSupportedArchivePath(file.path))
        .toList();
    if (archiveFiles.isEmpty) {
      return;
    }
    await extractArchivesWithQuotas(
      archiveFiles,
      destinationDirectory,
      deleteSourceArchives: true,
    );
  }

  /// Extracts [archiveFiles] into numbered subdirectories under
  /// [extractionRoot] while enforcing cumulative file-count and uncompressed
  /// byte quotas and blocking any symlink entries.
  Future<void> extractArchivesWithQuotas(
    List<File> archiveFiles,
    Directory extractionRoot, {
    required bool deleteSourceArchives,
  }) async {
    if (archiveFiles.length > maxArchiveCount) {
      throw _TerminalJobError(
        'Download exceeded maximum archive count ($maxArchiveCount).',
      );
    }
    var remainingFiles = archiveQuotas.maxFiles;
    var remainingBytes = archiveQuotas.maxUncompressedBytes;

    for (var index = 0; index < archiveFiles.length; index++) {
      final archiveFile = archiveFiles[index];
      if (remainingFiles <= 0 || remainingBytes <= 0) {
        throw _TerminalJobError(
          'Cumulative extracted archive quota exhausted before extracting '
          '"${path.basename(archiveFile.path)}".',
        );
      }
      final sanitizedStem = sanitizePathSegment(
        _archiveStem(archiveFile.path),
        fallback: 'archive',
      );
      final subdirectoryName =
          '${index.toString().padLeft(3, '0')}_$sanitizedStem';
      final targetSubdirectory = Directory(
        resolvePathWithinRoot(extractionRoot, subdirectoryName),
      );
      await targetSubdirectory.create(recursive: true);

      final remainingQuotas = ArchiveQuotas(
        maxFiles: remainingFiles,
        maxUncompressedBytes: remainingBytes,
        listTimeout: archiveQuotas.listTimeout,
        extractTimeout: archiveQuotas.extractTimeout,
      );
      try {
        await _archiveExtractor.extract(
          archiveFile,
          targetSubdirectory,
          quotas: remainingQuotas,
        );
      } on UpstreamError catch (error) {
        if (_isArchiveQuotaError(error.message)) {
          throw _TerminalJobError(error.message);
        }
        rethrow;
      }

      var extractedFiles = 0;
      var extractedBytes = 0;
      await for (final entity in targetSubdirectory.list(
        recursive: true,
        followLinks: false,
      )) {
        final entityType = FileSystemEntity.typeSync(
          entity.path,
          followLinks: false,
        );
        if (entityType == FileSystemEntityType.link) {
          throw _TerminalJobError(
            'Refusing to import symlink extracted from archive '
            '"${path.basename(archiveFile.path)}".',
          );
        }
        if (entityType != FileSystemEntityType.file) {
          continue;
        }
        extractedFiles += 1;
        if (extractedFiles > remainingFiles) {
          throw _TerminalJobError(
            'Cumulative extracted archive file count exceeded limit '
            '(${archiveQuotas.maxFiles}).',
          );
        }
        final fileLength = await File(entity.path).length();
        if (fileLength > remainingBytes - extractedBytes) {
          throw _TerminalJobError(
            'Cumulative extracted archive size exceeded limit '
            '(${archiveQuotas.maxUncompressedBytes} bytes).',
          );
        }
        extractedBytes += fileLength;
      }

      remainingFiles -= extractedFiles;
      remainingBytes -= extractedBytes;
      if (deleteSourceArchives) {
        await archiveFile.delete();
      }
    }
  }

  /// Resolves a download client path into [dataDirectory] or the configured
  /// [RemotePathMapper], rejecting symlink segments BEFORE symlink resolution.
  String mapRemoteStoragePath(String host, String remotePath) {
    final mapper = remotePathMapper;
    if (mapper == null) {
      final candidate = _toRelativeWithinRootIfAbsolute(
        dataDirectory,
        remotePath,
      );
      _rejectSymlinkSegments(dataDirectory, candidate);
      return resolvePathWithinRoot(dataDirectory, candidate);
    }
    final unresolvedRelativePath = _resolveUnresolvedMappedRelativePath(
      mapper: mapper,
      host: host,
      remotePath: remotePath,
    );
    if (unresolvedRelativePath != null) {
      _rejectSymlinkSegments(mapper.allowedLocalRoot, unresolvedRelativePath);
    }
    return mapper.mapPath(host: host, remotePath: remotePath);
  }

  static String? _resolveUnresolvedMappedRelativePath({
    required RemotePathMapper mapper,
    required String host,
    required String remotePath,
  }) {
    if (_hasControlOrNull(remotePath)) {
      return null;
    }
    final normalizedHost = host.trim().toLowerCase();
    final normalizedRemote = remotePath.trim().replaceAll(r'\', '/');
    if (normalizedRemote.split('/').contains('..')) {
      return null;
    }

    RemotePathMapping? bestMatch;
    var bestPrefixLength = -1;
    var matchedRemainder = '';

    for (final mapping in mapper.mappings) {
      if (mapping.host.trim().toLowerCase() != normalizedHost) {
        continue;
      }
      final normalizedPrefix = _stripTrailingSlash(
        mapping.remotePrefix.trim().replaceAll(r'\', '/'),
      );
      if (normalizedPrefix.isEmpty) {
        continue;
      }
      final remainder = _extractPrefixRemainder(
        normalizedRemote,
        normalizedPrefix,
      );
      if (remainder != null && normalizedPrefix.length > bestPrefixLength) {
        bestMatch = mapping;
        bestPrefixLength = normalizedPrefix.length;
        matchedRemainder = remainder;
      }
    }

    if (bestMatch == null || _hasControlOrNull(bestMatch.localPrefix)) {
      return null;
    }
    final normalizedLocal = _stripTrailingSlash(
      bestMatch.localPrefix.trim().replaceAll(r'\', '/'),
    );
    if (normalizedLocal.split('/').contains('..')) {
      return null;
    }

    final normalizedRootForward = _stripTrailingSlash(
      path
          .normalize(mapper.allowedLocalRoot.absolute.path)
          .replaceAll(r'\', '/'),
    );
    final compareLocal = Platform.isWindows
        ? normalizedLocal.toLowerCase()
        : normalizedLocal;
    final compareRoot = Platform.isWindows
        ? normalizedRootForward.toLowerCase()
        : normalizedRootForward;

    final String candidateLocalBase;
    if (compareLocal == compareRoot) {
      candidateLocalBase = '';
    } else if (compareLocal.startsWith('$compareRoot/')) {
      candidateLocalBase = normalizedLocal.substring(
        normalizedRootForward.length + 1,
      );
    } else if (path.isAbsolute(bestMatch.localPrefix) ||
        normalizedLocal.startsWith('/') ||
        RegExp(r'^[A-Za-z]:').hasMatch(normalizedLocal)) {
      return null;
    } else {
      candidateLocalBase = normalizedLocal;
    }

    return matchedRemainder.isEmpty
        ? candidateLocalBase
        : (candidateLocalBase.isEmpty
              ? matchedRemainder
              : '$candidateLocalBase/$matchedRemainder');
  }

  static String? _extractPrefixRemainder(
    String normalizedPath,
    String normalizedPrefix,
  ) {
    final comparePath = Platform.isWindows
        ? normalizedPath.toLowerCase()
        : normalizedPath;
    final comparePrefix = Platform.isWindows
        ? normalizedPrefix.toLowerCase()
        : normalizedPrefix;
    if (comparePath == comparePrefix) {
      return '';
    }
    if (comparePath.startsWith('$comparePrefix/')) {
      return normalizedPath.substring(normalizedPrefix.length + 1);
    }
    return null;
  }

  static String _stripTrailingSlash(String value) {
    var result = value;
    while (result.length > 1 && result.endsWith('/')) {
      result = result.substring(0, result.length - 1);
    }
    return result;
  }

  static bool _hasControlOrNull(String value) {
    for (var index = 0; index < value.length; index++) {
      final codeUnit = value.codeUnitAt(index);
      if (codeUnit == 0 || codeUnit < 0x20 || codeUnit == 0x7F) {
        return true;
      }
    }
    return false;
  }

  void _rejectSymlinkSegments(Directory root, String relativePath) {
    if (relativePath.contains('\x00') || path.isAbsolute(relativePath)) {
      return;
    }
    final normalized = relativePath.replaceAll(r'\', '/').trim();
    if (normalized.isEmpty ||
        normalized.startsWith('/') ||
        RegExp(r'^[A-Za-z]:').hasMatch(normalized)) {
      return;
    }
    final segments = normalized
        .split('/')
        .where((segment) => segment.isNotEmpty && segment != '.')
        .toList();
    if (segments.contains('..')) {
      return;
    }
    var current = path.normalize(root.absolute.path);
    for (final segment in segments) {
      current = path.join(current, segment);
      final type = FileSystemEntity.typeSync(current, followLinks: false);
      if (type == FileSystemEntityType.link) {
        throw _TerminalJobError(
          'Refusing to import symlinked download path "$current".',
        );
      }
      if (type == FileSystemEntityType.notFound) {
        return;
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

  static bool _matchesDownload({
    required Set<String> candidateCodes,
    required String itemId,
    required String itemName,
    required String? downloadId,
    required String externalId,
    String? releaseTitle,
  }) {
    if (downloadId != null && downloadId.trim().isNotEmpty) {
      return itemId.toLowerCase() == downloadId.trim().toLowerCase();
    }
    final normalizedItemName = itemName.trim().toLowerCase();
    final normalizedReleaseTitle = releaseTitle?.trim().toLowerCase();
    if (normalizedReleaseTitle != null &&
        normalizedReleaseTitle.isNotEmpty &&
        normalizedItemName == normalizedReleaseTitle) {
      return true;
    }
    for (final code in candidateCodes) {
      final codePattern = RegExp(
        '(?<![A-Za-z0-9])${RegExp.escape(code)}(?![A-Za-z0-9])',
        caseSensitive: false,
      );
      if (codePattern.hasMatch(itemName)) {
        return true;
      }
    }
    final trimmedExternalId = externalId.trim();
    if (trimmedExternalId.length < 6) {
      return false;
    }
    final boundaryPattern = RegExp(
      '(?<![A-Za-z0-9])${RegExp.escape(trimmedExternalId)}(?![A-Za-z0-9])',
      caseSensitive: false,
    );
    return boundaryPattern.hasMatch(itemName);
  }

  static String _archiveStem(String filePath) {
    final baseName = path.basename(filePath);
    final lower = baseName.toLowerCase();
    for (final extension in _supportedArchiveExtensions) {
      if (lower.endsWith(extension)) {
        return baseName.substring(0, baseName.length - extension.length);
      }
    }
    return path.basenameWithoutExtension(baseName);
  }

  static bool _isArchiveQuotaError(String message) {
    final lower = message.toLowerCase();
    return lower.contains('maximum file count limit') ||
        lower.contains('uncompressed size quota');
  }

  static bool _isSupportedArchivePath(String filePath) {
    final lower = filePath.toLowerCase();
    return _supportedArchiveExtensions.any(lower.endsWith);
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

  static String _buildUniqueChapterLabel({
    required String baseTitle,
    required num? chapterNumber,
    required num? volumeNumber,
    required int chapterIndex,
    required bool isMultiChapter,
  }) {
    final prefixParts = <String>[
      if (volumeNumber != null) 'Vol ${volumeNumber.toInt()}',
      if (chapterNumber != null) 'Ch $chapterNumber',
    ];
    final prefix = prefixParts.join(' ');
    if (prefix.isNotEmpty) {
      return baseTitle.isNotEmpty ? '$prefix - $baseTitle' : prefix;
    }
    if (baseTitle.isEmpty) {
      return 'Chapter ${chapterIndex + 1}';
    }
    return isMultiChapter
        ? '${(chapterIndex + 1).toString().padLeft(4, '0')} - $baseTitle'
        : baseTitle;
  }

  static String _toRelativeWithinRootIfAbsolute(
    Directory root,
    String candidatePath,
  ) {
    final trimmed = candidatePath.trim();
    if (!path.isAbsolute(trimmed)) {
      return trimmed;
    }
    final normalizedRoot = path.normalize(root.absolute.path);
    final normalizedCandidate = path.normalize(trimmed);
    final compareRoot = Platform.isWindows
        ? normalizedRoot.toLowerCase()
        : normalizedRoot;
    final compareCandidate = Platform.isWindows
        ? normalizedCandidate.toLowerCase()
        : normalizedCandidate;
    final rootPrefix = compareRoot.endsWith(path.separator)
        ? compareRoot
        : '$compareRoot${path.separator}';
    if (compareCandidate == compareRoot) {
      return '.';
    }
    if (!compareCandidate.startsWith(rootPrefix)) {
      throw _TerminalJobError(
        'Completed download path "$candidatePath" is outside data directory.',
      );
    }
    return path.relative(normalizedCandidate, from: normalizedRoot);
  }

  Duration _computeBackoff(int attempts) {
    final exponent = min(attempts - 1, 10);
    final candidateMs = baseBackoff.inMilliseconds * (1 << exponent);
    return Duration(milliseconds: min(candidateMs, maxBackoff.inMilliseconds));
  }
}

Map<String, Object?> _stringKeyMap(Map<Object?, Object?> raw) =>
    <String, Object?>{
      for (final entry in raw.entries)
        if (entry.key is String) entry.key as String: entry.value,
    };
