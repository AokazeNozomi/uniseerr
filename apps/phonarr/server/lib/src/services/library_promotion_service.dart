import 'dart:io';

import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/jellyfin_notifier.dart';
import '../domain/phonarr_models.dart';
import '../pipeline/asmr_importer.dart';
import '../storage/phonarr_database.dart';

/// Input metadata describing a release directory to promote and index into
/// Phonarr's library.
@immutable
final class AsmrImportRequest {
  const AsmrImportRequest({
    required this.providerId,
    required this.externalId,
    this.workCode,
    required this.title,
    this.circle,
    this.voiceActors = const <String>[],
    this.tags = const <String>[],
    this.isAdult = false,
    this.stagingId,
    this.beforePublish,
    required this.sourceDirectory,
    this.sourceLanguage,
    this.targetLanguage,
    this.lrcMode,
    this.requestTranslation = false,
  });

  final String providerId;
  final String externalId;
  final String? workCode;
  final String title;
  final String? circle;
  final List<String> voiceActors;
  final List<String> tags;
  final bool isAdult;
  final String? stagingId;
  final void Function()? beforePublish;
  final Directory sourceDirectory;
  final String? sourceLanguage;
  final String? targetLanguage;
  final String? lrcMode;
  final bool requestTranslation;
}

/// Result produced after promoting, indexing, and dispatching notifications for
/// an ASMR work.
@immutable
final class AsmrImportResult {
  const AsmrImportResult({
    required this.workRecord,
    required this.targetDirectory,
    required this.keigosubJobSubmitted,
    required this.warnings,
  });

  final AsmrWorkRecord workRecord;
  final Directory targetDirectory;
  final bool keigosubJobSubmitted;
  final List<String> warnings;
}

/// Orchestrates SQLite persistence, Jellyfin refreshes, and KeigoSub job
/// submissions around the pure-filesystem [AsmrImporter].
final class LibraryPromotionService {
  LibraryPromotionService({
    required this.database,
    required this.asmrImporter,
    required this.jellyfinNotifier,
    required this.keigoSubClient,
    SecretRedactor? redactor,
    Logger? logger,
    DateTime Function()? clock,
  }) : _redactor = redactor ?? SecretRedactor(),
       _logger = logger ?? Logger('phonarr.promotion'),
       _clock = clock ?? DateTime.now;

  final PhonarrDatabase database;
  final AsmrImporter asmrImporter;
  final JellyfinNotifier jellyfinNotifier;
  final KeigoSubClient keigoSubClient;
  final SecretRedactor _redactor;
  final Logger _logger;
  final DateTime Function() _clock;
  final Set<String> _reservedFolders = <String>{};

  /// Single owner of symlink-safe KeigoSub job submission and subtitle-state
  /// persistence used by [importWork], `FulfillmentService`, and `JobWorker`.
  Future<KeigoSubJobResult> submitWorkForTranslation({
    required String providerId,
    required String externalId,
    String? workCode,
    required String targetPath,
    required String title,
    String? circle,
    List<String> voiceActors = const <String>[],
    List<String>? scriptPaths,
    String? sourceLanguage,
    String? targetLanguage,
    required String lrcMode,
    String initialSubtitlesStatus = 'queued',
    bool rethrowAsTerminalJobError = false,
  }) async {
    final targetType = await FileSystemEntity.type(
      targetPath,
      followLinks: false,
    );
    if (targetType == FileSystemEntityType.link) {
      throw const ForbiddenError(
        'Refusing to submit symlinked library target to KeigoSub.',
      );
    }
    final resolvedScriptPaths =
        scriptPaths ?? await _collectSafeScriptPaths(targetPath);
    final KeigoSubJobResult result;
    try {
      result = await keigoSubClient.submitJob(
        externalId: workCode ?? externalId,
        targetPath: targetPath,
        title: title,
        groupName: circle,
        castNames: voiceActors,
        scriptPaths: resolvedScriptPaths,
        source: 'phonarr',
        sourceLanguage: sourceLanguage,
        targetLanguage: targetLanguage,
        lrcMode: lrcMode,
      );
    } on DomainError catch (error) {
      final safeMessage = _redactor.redactString(error.message);
      database.works.updateSubtitleState(
        providerId: providerId,
        externalId: externalId,
        subtitlesStatus: 'error',
        subtitlesError: safeMessage,
      );
      if (rethrowAsTerminalJobError) {
        throw TerminalJobError(safeMessage);
      }
      if (safeMessage == error.message) {
        rethrow;
      }
      throw withRedactedDomainErrorMessage(error, safeMessage);
    }
    final persistedStatus = initialSubtitlesStatus == 'queued'
        ? result.status
        : initialSubtitlesStatus;
    database.works.updateSubtitleState(
      providerId: providerId,
      externalId: externalId,
      lrcMode: lrcMode,
      subtitlesStatus: persistedStatus,
      clearSubtitlesError: true,
    );
    return result;
  }

  Future<List<String>> _collectSafeScriptPaths(String targetPath) async {
    final scriptsDir = Directory(path.join(targetPath, '_scripts'));
    final scriptsDirType = await FileSystemEntity.type(
      scriptsDir.path,
      followLinks: false,
    );
    if (scriptsDirType == FileSystemEntityType.link) {
      throw const ForbiddenError(
        'Refusing to read symlinked _scripts directory.',
      );
    }
    final scriptPaths = <String>[];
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
    return scriptPaths;
  }

  /// Promotes [request] via [asmrImporter], records it in SQLite, schedules a
  /// Jellyfin refresh, and optionally submits a KeigoSub subtitle job.
  Future<AsmrImportResult> importWork(AsmrImportRequest request) async {
    final preferLossless = database.settings.getBool(
      'preferLossless',
      defaultValue: true,
    );
    final transcodeWavToFlac = database.settings.getBool(
      'transcodeWavToFlac',
      defaultValue: true,
    );
    final effectiveLrcMode = resolveLrcMode(
      request.lrcMode,
      fallback: database.settings.getDefaultLrcMode(),
    );

    String? reservedFolderKey;
    final AsmrStageResult staged;
    final List<String> warnings;
    final AsmrWorkRecord workRecord;
    try {
      staged = await asmrImporter.stageAndPromoteWork(
        AsmrStageRequest(
          providerId: request.providerId,
          externalId: request.externalId,
          workCode: request.workCode,
          title: request.title,
          circle: request.circle,
          voiceActors: request.voiceActors,
          preferLossless: preferLossless,
          transcodeWavToFlac: transcodeWavToFlac,
          stagingId: request.stagingId,
          beforePublish: request.beforePublish,
          reserveFolder: (candidateFolderName) {
            final key = candidateFolderName.toLowerCase();
            if (_reservedFolders.contains(key)) {
              return false;
            }
            final existing = database.works.findByRelativePath(
              candidateFolderName,
            );
            if (existing != null &&
                (existing.providerId != request.providerId ||
                    existing.externalId != request.externalId)) {
              return false;
            }
            _reservedFolders.add(key);
            reservedFolderKey = key;
            return true;
          },
          sourceDirectory: request.sourceDirectory,
        ),
      );
      warnings = List<String>.from(staged.warnings);

      workRecord = AsmrWorkRecord(
        externalId: request.externalId,
        providerId: request.providerId,
        workCode: request.workCode,
        title: request.title,
        circle: request.circle,
        voiceActors: request.voiceActors,
        tags: request.tags,
        isAdult: request.isAdult,
        relativePath: staged.relativePath,
        trackCount: staged.trackCount,
        hasScripts: staged.hasScripts,
        hasExtras: staged.hasExtras,
        extrasCount: staged.extrasCount,
        audioFormat: staged.audioFormat,
        updatedAt: formatSqliteUtcTimestamp(_clock()),
      );
      database.works.upsert(workRecord);
    } finally {
      if (reservedFolderKey != null) {
        _reservedFolders.remove(reservedFolderKey);
      }
    }
    jellyfinNotifier.scheduleRefresh();

    var keigosubSubmitted = false;
    if (request.requestTranslation) {
      if (keigoSubClient.isConfigured) {
        try {
          final promotedScriptPaths = staged.scriptNames
              .map(
                (name) =>
                    path.join(staged.targetDirectory.path, '_scripts', name),
              )
              .toList(growable: false);
          await submitWorkForTranslation(
            providerId: request.providerId,
            externalId: request.externalId,
            workCode: request.workCode,
            targetPath: staged.targetDirectory.path,
            title: request.title,
            circle: request.circle,
            voiceActors: request.voiceActors,
            scriptPaths: promotedScriptPaths,
            sourceLanguage: request.sourceLanguage,
            targetLanguage: request.targetLanguage,
            lrcMode: effectiveLrcMode,
          );
          keigosubSubmitted = true;
        } on DomainError catch (error) {
          final safeMessage = _redactor.redactString(error.message);
          _logger.warning(
            'KeigoSub job submission failed for ${request.externalId}: '
            '$safeMessage',
          );
          warnings.add('KeigoSub submission skipped: $safeMessage');
        }
      } else {
        warnings.add('Translation requested, but KeigoSub is not configured.');
      }
    }

    final persistedWork =
        database.works.findByKey(request.providerId, request.externalId) ??
        workRecord;
    return AsmrImportResult(
      workRecord: persistedWork,
      targetDirectory: staged.targetDirectory,
      keigosubJobSubmitted: keigosubSubmitted,
      warnings: warnings,
    );
  }

  /// Scans `ASMR_DIR` and reconciles discovered folders with `asmr_works`
  /// inside one atomic SQLite transaction, matching existing rows by
  /// `relative_path` first and then `external_id`.
  Future<int> scanLibrary() async {
    final folders = await asmrImporter.scanWorkFolders();
    final now = formatSqliteUtcTimestamp(_clock());
    database.manager.runInImmediateTransaction((_) {
      for (final folder in folders) {
        final fallbackExternalId =
            folder.workCode ??
            sanitizePathSegment(
              folder.relativePath,
              fallback: folder.relativePath,
            );
        AsmrWorkRecord? existing = database.works.findByRelativePath(
          folder.relativePath,
        );
        if (existing == null) {
          try {
            existing = database.works.findByExternalId(fallbackExternalId);
          } on ConflictError {
            existing = null;
          }
        }
        database.works.upsert(
          AsmrWorkRecord(
            externalId: existing?.externalId ?? fallbackExternalId,
            providerId: existing?.providerId ?? 'local',
            workCode: existing?.workCode ?? folder.workCode,
            title: existing?.title ?? folder.relativePath,
            circle: existing?.circle,
            voiceActors: existing?.voiceActors ?? const <String>[],
            tags: existing?.tags ?? const <String>[],
            isAdult: existing?.isAdult ?? false,
            relativePath: folder.relativePath,
            trackCount: folder.trackCount,
            hasScripts: folder.hasScripts,
            hasExtras: folder.hasExtras,
            extrasCount: folder.extrasCount,
            audioFormat: folder.audioFormat,
            jellyfinItemId: existing?.jellyfinItemId,
            updatedAt: now,
          ),
        );
      }
    });
    if (folders.isNotEmpty) {
      jellyfinNotifier.scheduleRefresh();
    }
    return folders.length;
  }
}
