import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/runner_rpc_client.dart';
import '../domain/inkarr_models.dart';
import '../pipeline/cbz_archive.dart';
import '../storage/inkarr_database.dart';
import 'extension_service.dart';
import 'fulfillment_service.dart';
import 'library_service.dart';

/// Summary returned by [ChapterMonitorService.checkDueWorks].
@immutable
final class ChapterCheckSummary {
  const ChapterCheckSummary({
    required this.checked,
    required this.enqueued,
    required this.skipped,
    this.rateLimitedExtensions = const <String>[],
  });

  final int checked;
  final int enqueued;
  final int skipped;
  final List<String> rateLimitedExtensions;

  Map<String, Object?> toJson() => <String, Object?>{
    'checked': checked,
    'enqueued': enqueued,
    'skipped': skipped,
    'rateLimitedExtensions': rateLimitedExtensions,
  };
}

/// Result returned by [ChapterMonitorService.checkSingleWork].
@immutable
final class ChapterSingleCheckResult {
  const ChapterSingleCheckResult({
    required this.checked,
    required this.enqueued,
    required this.skipped,
    required this.newChapters,
    this.rateLimited = false,
    this.seriesStatus,
    this.reason,
  });

  final int checked;
  final int enqueued;
  final int skipped;
  final int newChapters;
  final bool rateLimited;
  final String? seriesStatus;
  final String? reason;

  Map<String, Object?> toJson() => <String, Object?>{
    'checked': checked,
    'enqueued': enqueued,
    'skipped': skipped,
    'newChapters': newChapters,
    if (rateLimited) 'rateLimited': rateLimited,
    if (seriesStatus != null) 'seriesStatus': seriesStatus,
    if (reason != null) 'reason': reason,
  };
}

/// Rate-safe Mihon/Suwayomi-style ongoing manga chapter monitor.
///
/// Enforces explicit opt-in (`monitored = 1`), a bounded drip cap per run,
/// strictly sequential per-extension requests (`concurrency = 1`) with polite
/// spacing, progressive backoff (`base -> 2x -> 4x`, capped at 30 days),
/// automatic unmonitoring on `completed`/`cancelled`, deduplication against
/// both `downloaded_chapters_json` and on-disk `.cbz` chapter numbers,
/// active-request deduplication, and per-extension circuit breakers on HTTP 429
/// or 3 consecutive upstream errors.
final class ChapterMonitorService {
  ChapterMonitorService({
    required this.database,
    required this.extensionService,
    required this.runnerClient,
    required this.libraryService,
    required this.fulfillmentService,
    this.tickInterval = const Duration(minutes: 60),
    this.delayBetweenWorks = const Duration(seconds: 5),
    Future<void> Function(Duration)? sleeper,
    this.defaultMaxWorksPerRun = 10,
    this.cooldownDuration = const Duration(hours: 1),
    this.maxConsecutiveErrorsBeforeCooldown = 3,
    SecretRedactor? redactor,
    Logger? logger,
    DateTime Function()? clock,
  }) : _sleeper = sleeper ?? Future<void>.delayed,
       _redactor = redactor ?? SecretRedactor(),
       _logger = logger ?? Logger('inkarr.chapter_monitor'),
       _clock = clock ?? DateTime.now;

  static final RegExp _explicitChapterNumberPattern = RegExp(
    r'(?:^|[\s._\-\[\(])ch(?:apter)?\.?\s*(\d+(?:\.\d+)?)(?=$|[\s._\-\]\)\-])',
    caseSensitive: false,
  );
  static final RegExp _bracketedTagPattern = RegExp(r'\([^()]*\)|\[[^\[\]]*\]');
  static final RegExp _standaloneChapterNumberPattern = RegExp(
    r'(?:^|[\s._\-])c(\d+(?:\.\d+)?)(?=$|[\s._\-])',
    caseSensitive: false,
  );
  static final RegExp _retryAfterSecondsPattern = RegExp(
    r'retry[\s_-]?after[^0-9]{0,12}(\d+)',
    caseSensitive: false,
  );

  final InkarrDatabase database;
  final ExtensionService extensionService;
  final RunnerRpcClient runnerClient;
  final LibraryService libraryService;
  final FulfillmentService fulfillmentService;
  final Duration tickInterval;
  final Duration delayBetweenWorks;
  final Future<void> Function(Duration) _sleeper;
  final int defaultMaxWorksPerRun;
  final Duration cooldownDuration;
  final int maxConsecutiveErrorsBeforeCooldown;
  final SecretRedactor _redactor;
  final Logger _logger;
  final DateTime Function() _clock;

  final Map<String, DateTime> _extensionCooldownUntil = <String, DateTime>{};
  final Map<String, int> _extensionConsecutiveErrors = <String, int>{};
  final Map<String, ConcurrencyGate> _extensionGates =
      <String, ConcurrencyGate>{};

  ConcurrencyGate _gateForExtension(String extensionId) =>
      _extensionGates.putIfAbsent(extensionId, () => ConcurrencyGate(1));

  Timer? _timer;
  bool _stopping = false;
  Future<ChapterCheckSummary>? _inFlightCheck;
  final Set<Future<ChapterSingleCheckResult>> _inFlightSingleChecks =
      <Future<ChapterSingleCheckResult>>{};

  /// Computes progressive backoff interval in days, capped at 30 days.
  ///
  /// For the default 7-day cadence this yields `7d -> 14d -> 28d -> 30d`.
  static int computeBackoffDays({
    required int baseIntervalDays,
    required int consecutiveNoUpdateChecks,
  }) {
    if (baseIntervalDays <= 0) {
      return 0;
    }
    final exponent = min(max(consecutiveNoUpdateChecks, 0), 3);
    final candidate = baseIntervalDays * (1 << exponent);
    return min(30, candidate);
  }

  /// Returns the active cooldown expiry timestamp for [extensionId], if any.
  DateTime? cooldownUntilFor(String extensionId) =>
      _extensionCooldownUntil[extensionId];

  /// Starts the periodic background chapter-check timer when [tickInterval] is
  /// positive.
  void start() {
    if (_timer != null || tickInterval <= Duration.zero) {
      return;
    }
    _stopping = false;
    _timer = Timer.periodic(tickInterval, (_) {
      unawaited(
        checkDueWorks().catchError((Object error, StackTrace stackTrace) {
          _logger.warning(
            'Scheduled chapter monitor run failed: '
            '${_redactor.redactString(error.toString())}',
          );
          return const ChapterCheckSummary(checked: 0, enqueued: 0, skipped: 0);
        }),
      );
    });
  }

  /// Cancels the periodic timer and awaits any active check cycle or manual
  /// single-work check.
  Future<void> stop() async {
    _stopping = true;
    _timer?.cancel();
    _timer = null;
    final active = _inFlightCheck;
    if (active != null) {
      await active;
    }
    if (_inFlightSingleChecks.isNotEmpty) {
      await Future.wait(
        List<Future<ChapterSingleCheckResult>>.from(_inFlightSingleChecks),
      );
    }
  }

  /// Enables or disables ongoing monitoring for one work and updates its next
  /// scheduled check timestamp accordingly.
  MangaWorkRecord setWorkMonitoring({
    required String externalId,
    String? providerId,
    required bool monitored,
    DateTime? now,
  }) {
    final work = _requireWork(externalId, providerId: providerId);
    final effectiveNow = (now ?? _clock()).toUtc();
    final intervalDays = parseChapterMonitorIntervalDays(
      database.settings.get('chapterMonitorIntervalDays'),
    );
    final nextCheckAt = monitored && intervalDays > 0
        ? formatSqliteUtcTimestamp(
            effectiveNow.add(Duration(days: intervalDays)),
          )
        : null;
    return database.works.updateMonitoringState(
      providerId: work.providerId,
      externalId: work.externalId,
      monitored: monitored,
      nextChapterCheckAt: nextCheckAt,
      resetBackoff: monitored,
    )!;
  }

  /// Checks up to [maxWorksPerRun] due monitored works grouped by extension,
  /// strictly sequentially per extension with circuit-breaker cooldowns.
  Future<ChapterCheckSummary> checkDueWorks({
    int? maxWorksPerRun,
    DateTime? now,
  }) async {
    if (_inFlightCheck != null) {
      return const ChapterCheckSummary(checked: 0, enqueued: 0, skipped: 0);
    }
    final future = _runDueWorks(
      maxWorksPerRun: maxWorksPerRun ?? defaultMaxWorksPerRun,
      now: (now ?? _clock()).toUtc(),
    );
    _inFlightCheck = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlightCheck, future)) {
        _inFlightCheck = null;
      }
    }
  }

  /// Performs an immediate single-work update check while respecting active
  /// request dedup, chapter dedup, and per-extension cooldowns.
  Future<ChapterSingleCheckResult> checkSingleWork({
    required String externalId,
    String? providerId,
    DateTime? now,
  }) async {
    final work = _requireWork(externalId, providerId: providerId);
    final effectiveNow = (now ?? _clock()).toUtc();
    final future = _checkSingleWorkImpl(work, effectiveNow);
    _inFlightSingleChecks.add(future);
    try {
      return await future;
    } finally {
      _inFlightSingleChecks.remove(future);
    }
  }

  Future<ChapterCheckSummary> _runDueWorks({
    required int maxWorksPerRun,
    required DateTime now,
  }) async {
    final intervalDays = parseChapterMonitorIntervalDays(
      database.settings.get('chapterMonitorIntervalDays'),
    );
    if (intervalDays <= 0) {
      return const ChapterCheckSummary(checked: 0, enqueued: 0, skipped: 0);
    }
    final activeCooldownIds = <String>{
      for (final extensionId in _extensionCooldownUntil.keys.toList(
        growable: false,
      ))
        if (_isExtensionInCooldown(extensionId, now)) extensionId,
    };
    final safeMax = maxWorksPerRun < 1 ? 1 : maxWorksPerRun;
    final dueWorks = database.works.listDueMonitoredWorks(
      nowIso: formatSqliteUtcTimestamp(now),
      limit: safeMax,
      excludeProviderIds: activeCooldownIds,
    );
    if (dueWorks.isEmpty) {
      return ChapterCheckSummary(
        checked: 0,
        enqueued: 0,
        skipped: 0,
        rateLimitedExtensions: List<String>.unmodifiable(activeCooldownIds),
      );
    }

    final grouped = <String, List<MangaWorkRecord>>{};
    for (final work in dueWorks) {
      grouped.putIfAbsent(work.providerId, () => <MangaWorkRecord>[]).add(work);
    }

    var checked = 0;
    var enqueued = 0;
    var skipped = 0;
    final rateLimited = <String>[...activeCooldownIds];

    for (final entry in grouped.entries) {
      if (_stopping) {
        break;
      }
      final extensionId = entry.key;
      final worksForExt = entry.value;

      if (_isExtensionInCooldown(extensionId, now)) {
        skipped += worksForExt.length;
        if (!rateLimited.contains(extensionId)) {
          rateLimited.add(extensionId);
        }
        continue;
      }

      final extension = database.extensions.getExtension(extensionId);
      if (extension == null || !extension.isApprovedAndMatched) {
        skipped += worksForExt.length;
        continue;
      }

      for (var index = 0; index < worksForExt.length; index++) {
        if (_stopping) {
          break;
        }
        final work = worksForExt[index];
        final ChapterSingleCheckResult outcome;
        try {
          outcome = await _gateForExtension(extension.id).run(() async {
            if (_isExtensionInCooldown(extension.id, now)) {
              return const ChapterSingleCheckResult(
                checked: 0,
                enqueued: 0,
                skipped: 1,
                newChapters: 0,
                rateLimited: true,
                reason: 'rate_limited',
              );
            }
            return _inspectWork(
              work: work,
              extension: extension,
              baseIntervalDays: intervalDays,
              now: now,
            );
          });
        } on Object catch (error) {
          _logger.warning(
            'Chapter monitor check failed unexpectedly for '
            '"${work.providerId}:${work.externalId}": '
            '${_redactor.redactString(error.toString())}',
          );
          skipped += 1;
          continue;
        }
        checked += outcome.checked;
        enqueued += outcome.enqueued;
        skipped += outcome.skipped;
        if (outcome.rateLimited) {
          if (!rateLimited.contains(extensionId)) {
            rateLimited.add(extensionId);
          }
          break;
        }
        if (outcome.checked > 0 &&
            index + 1 < worksForExt.length &&
            delayBetweenWorks > Duration.zero &&
            !_stopping) {
          await _sleeper(delayBetweenWorks);
        }
      }
    }

    return ChapterCheckSummary(
      checked: checked,
      enqueued: enqueued,
      skipped: skipped,
      rateLimitedExtensions: List<String>.unmodifiable(rateLimited),
    );
  }

  Future<ChapterSingleCheckResult> _checkSingleWorkImpl(
    MangaWorkRecord work,
    DateTime now,
  ) async {
    if (_isExtensionInCooldown(work.providerId, now)) {
      return const ChapterSingleCheckResult(
        checked: 0,
        enqueued: 0,
        skipped: 1,
        newChapters: 0,
        rateLimited: true,
        reason: 'rate_limited',
      );
    }
    final extension = database.extensions.getExtension(work.providerId);
    if (extension == null || !extension.isApprovedAndMatched) {
      return const ChapterSingleCheckResult(
        checked: 0,
        enqueued: 0,
        skipped: 1,
        newChapters: 0,
        reason: 'extension_unavailable',
      );
    }
    final rawIntervalDays = parseChapterMonitorIntervalDays(
      database.settings.get('chapterMonitorIntervalDays'),
    );
    final effectiveBaseDays = rawIntervalDays > 0
        ? rawIntervalDays
        : defaultChapterMonitorIntervalDays;
    return _gateForExtension(extension.id).run(() async {
      if (_isExtensionInCooldown(extension.id, now)) {
        return const ChapterSingleCheckResult(
          checked: 0,
          enqueued: 0,
          skipped: 1,
          newChapters: 0,
          rateLimited: true,
          reason: 'rate_limited',
        );
      }
      return _inspectWork(
        work: work,
        extension: extension,
        baseIntervalDays: effectiveBaseDays,
        now: now,
      );
    });
  }

  Future<ChapterSingleCheckResult> _inspectWork({
    required MangaWorkRecord work,
    required InstalledExtension extension,
    required int baseIntervalDays,
    required DateTime now,
  }) async {
    if (database.works.hasActiveRequestForWork(
      providerId: work.providerId,
      externalId: work.externalId,
    )) {
      return const ChapterSingleCheckResult(
        checked: 0,
        enqueued: 0,
        skipped: 1,
        newChapters: 0,
        reason: 'active_request',
      );
    }

    final canonicalExternalId = work.canonicalIds[extension.id]?.trim();
    final targetExternalId =
        (canonicalExternalId != null && canonicalExternalId.isNotEmpty)
        ? canonicalExternalId
        : work.externalId;

    final RunnerMangaDetail detailResult;
    try {
      detailResult = await extensionService.withStagedExtension(
        extension.id,
        (stagedId) => runnerClient.getItem(
          stagedId: stagedId,
          externalId: targetExternalId,
          settings: extension.settings,
        ),
      );
      _extensionConsecutiveErrors[extension.id] = 0;
    } on RateLimitError catch (error) {
      final cooldown = _resolveRateLimitCooldown(error);
      _extensionCooldownUntil[extension.id] = now.add(cooldown);
      _extensionConsecutiveErrors[extension.id] = 0;
      _logger.warning(
        'Chapter monitor rate-limited on "${extension.id}"; '
        'cooling down for ${cooldown.inMinutes}m.',
      );
      return const ChapterSingleCheckResult(
        checked: 1,
        enqueued: 0,
        skipped: 0,
        newChapters: 0,
        rateLimited: true,
        reason: 'rate_limited',
      );
    } on Object catch (error) {
      final errorCount = (_extensionConsecutiveErrors[extension.id] ?? 0) + 1;
      _logger.warning(
        'Chapter monitor check failed for "${work.providerId}:${work.externalId}" '
        '(error $errorCount/$maxConsecutiveErrorsBeforeCooldown): '
        '${_redactor.redactString(error.toString())}',
      );
      if (errorCount >= maxConsecutiveErrorsBeforeCooldown) {
        _extensionCooldownUntil[extension.id] = now.add(cooldownDuration);
        _extensionConsecutiveErrors[extension.id] = 0;
        return const ChapterSingleCheckResult(
          checked: 1,
          enqueued: 0,
          skipped: 0,
          newChapters: 0,
          rateLimited: true,
          reason: 'circuit_breaker_open',
        );
      }
      _extensionConsecutiveErrors[extension.id] = errorCount;
      return const ChapterSingleCheckResult(
        checked: 1,
        enqueued: 0,
        skipped: 0,
        newChapters: 0,
        reason: 'upstream_error',
      );
    }

    final nowIso = formatSqliteUtcTimestamp(now);
    final seriesStatus = extractSeriesStatusFromDetail(
      detailResult.detail,
      detailResult.context,
    );

    if (isTerminalSeriesStatus(seriesStatus)) {
      database.works.recordChapterCheckResult(
        providerId: work.providerId,
        externalId: work.externalId,
        lastChapterCheckAt: nowIso,
        nextChapterCheckAt: null,
        consecutiveNoUpdateChecks: 0,
        monitored: false,
        seriesStatus: seriesStatus,
      );
      return ChapterSingleCheckResult(
        checked: 1,
        enqueued: 0,
        skipped: 0,
        newChapters: 0,
        seriesStatus: seriesStatus,
        reason: 'series_finished',
      );
    }

    final knownChapterKeys = await _collectKnownChapterKeys(work);
    final sortedChapters = List<RunnerChapterEntry>.from(detailResult.chapters)
      ..sort((left, right) => left.sourceOrder.compareTo(right.sourceOrder));
    final newChapterIds = <String>[];
    for (final chapter in sortedChapters) {
      final chapterId = chapter.chapterId.trim();
      if (chapterId.isEmpty) {
        continue;
      }
      if (knownChapterKeys.contains(chapterId)) {
        continue;
      }
      if (chapter.chapterNumber != null &&
          knownChapterKeys.contains(
            normalizeChapterNumberKey(chapter.chapterNumber!),
          )) {
        continue;
      }
      newChapterIds.add(chapterId);
    }

    if (newChapterIds.isNotEmpty) {
      await fulfillmentService.createRequest(
        FulfillmentRequestPayload(
          providerId: work.providerId,
          externalId: work.externalId,
          title: work.title,
          requestedBy: 'chapter-monitor',
          isAdult: work.isAdult,
          creators: work.authors,
          tags: work.tags,
          options: <String, Object?>{
            'chapterIds': newChapterIds,
            'isOneshot': false,
          },
        ),
      );
      final nextCheckAt = formatSqliteUtcTimestamp(
        now.add(Duration(days: baseIntervalDays)),
      );
      database.works.recordChapterCheckResult(
        providerId: work.providerId,
        externalId: work.externalId,
        lastChapterCheckAt: nowIso,
        nextChapterCheckAt: nextCheckAt,
        consecutiveNoUpdateChecks: 0,
        seriesStatus: seriesStatus,
      );
      return ChapterSingleCheckResult(
        checked: 1,
        enqueued: 1,
        skipped: 0,
        newChapters: newChapterIds.length,
        seriesStatus: seriesStatus,
      );
    }

    final nextNoUpdateCount = work.consecutiveNoUpdateChecks + 1;
    final backoffDays = computeBackoffDays(
      baseIntervalDays: baseIntervalDays,
      consecutiveNoUpdateChecks: nextNoUpdateCount,
    );
    final nextCheckAt = formatSqliteUtcTimestamp(
      now.add(Duration(days: backoffDays)),
    );
    database.works.recordChapterCheckResult(
      providerId: work.providerId,
      externalId: work.externalId,
      lastChapterCheckAt: nowIso,
      nextChapterCheckAt: nextCheckAt,
      consecutiveNoUpdateChecks: nextNoUpdateCount,
      seriesStatus: seriesStatus,
    );
    return ChapterSingleCheckResult(
      checked: 1,
      enqueued: 0,
      skipped: 0,
      newChapters: 0,
      seriesStatus: seriesStatus,
    );
  }

  Future<Set<String>> _collectKnownChapterKeys(MangaWorkRecord work) async {
    final keys = <String>{
      for (final key in work.downloadedChapterIds)
        if (key.trim().isNotEmpty) key.trim(),
    };
    List<File> cbzFiles = const <File>[];
    try {
      cbzFiles = await libraryService.cbzPackager.resolveWorkCbzFiles(work);
    } on DomainError {
      cbzFiles = const <File>[];
    }
    for (final cbzFile in cbzFiles) {
      final baseName = path.basenameWithoutExtension(cbzFile.path);
      final parsedChapterNumber = _parseFilenameChapterNumber(baseName);
      if (parsedChapterNumber != null) {
        keys.add(normalizeChapterNumberKey(parsedChapterNumber));
      }
      try {
        final summary = await inspectCbzFile(cbzFile);
        final rawNumber = summary.comicInfo?.number?.trim();
        if (rawNumber != null && rawNumber.isNotEmpty) {
          final parsed = double.tryParse(
            rawNumber.replaceFirst(
              RegExp(r'^#|^ch(?:apter)?\.?\s*|^c', caseSensitive: false),
              '',
            ),
          );
          if (parsed != null) {
            keys.add(normalizeChapterNumberKey(parsed));
          }
        }
      } on DomainError {
        // Ignore unreadable/invalid sibling CBZ when scanning dedup keys.
      }
    }
    return keys;
  }

  static double? _parseFilenameChapterNumber(String baseName) {
    final explicitMatch = _explicitChapterNumberPattern.firstMatch(baseName);
    if (explicitMatch != null) {
      return double.tryParse(explicitMatch.group(1)!);
    }
    var stripped = baseName;
    while (true) {
      final next = stripped.replaceAll(_bracketedTagPattern, ' ');
      if (next == stripped) {
        break;
      }
      stripped = next;
    }
    final fallbackMatch = _standaloneChapterNumberPattern.firstMatch(stripped);
    if (fallbackMatch != null) {
      return double.tryParse(fallbackMatch.group(1)!);
    }
    return null;
  }

  bool _isExtensionInCooldown(String extensionId, DateTime now) {
    final until = _extensionCooldownUntil[extensionId];
    if (until == null) {
      return false;
    }
    if (!until.isAfter(now)) {
      _extensionCooldownUntil.remove(extensionId);
      return false;
    }
    return true;
  }

  Duration _resolveRateLimitCooldown(RateLimitError error) {
    const maxCooldown = Duration(hours: 24);
    var candidate = cooldownDuration;
    final retryAfter = error.retryAfter;
    if (retryAfter != null && retryAfter > candidate) {
      candidate = retryAfter > maxCooldown ? maxCooldown : retryAfter;
    }
    final match = _retryAfterSecondsPattern.firstMatch(error.message);
    if (match != null) {
      final seconds = int.tryParse(match.group(1)!);
      if (seconds == null || seconds > maxCooldown.inSeconds) {
        if (maxCooldown > candidate) {
          candidate = maxCooldown;
        }
      } else {
        final parsed = Duration(seconds: seconds);
        if (parsed > candidate) {
          candidate = parsed;
        }
      }
    }
    return candidate;
  }

  MangaWorkRecord _requireWork(String externalId, {String? providerId}) {
    final normalizedProvider = providerId?.trim();
    final work = (normalizedProvider != null && normalizedProvider.isNotEmpty)
        ? database.works.findByKey(normalizedProvider, externalId)
        : database.works.findByExternalId(externalId);
    if (work == null) {
      throw NotFoundError('Library work "$externalId" was not found.');
    }
    return work;
  }
}
