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
    Logger? logger,
  }) : _logger = logger ?? Logger('phonarr.promotion');

  final PhonarrDatabase database;
  final AsmrImporter asmrImporter;
  final JellyfinNotifier jellyfinNotifier;
  final KeigoSubClient keigoSubClient;
  final Logger _logger;
  final Set<String> _reservedFolders = <String>{};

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
        updatedAt: formatSqliteUtcTimestamp(DateTime.now()),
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
          await keigoSubClient.submitJob(
            externalId: request.workCode ?? request.externalId,
            targetPath: staged.targetDirectory.path,
            title: request.title,
            groupName: request.circle,
            castNames: request.voiceActors,
            scriptPaths: promotedScriptPaths,
            source: 'phonarr',
            sourceLanguage: request.sourceLanguage,
            targetLanguage: request.targetLanguage,
            lrcMode: effectiveLrcMode,
          );
          database.works.updateSubtitleState(
            providerId: request.providerId,
            externalId: request.externalId,
            lrcMode: effectiveLrcMode,
            subtitlesStatus: 'queued',
            clearSubtitlesError: true,
          );
          keigosubSubmitted = true;
        } on DomainError catch (error) {
          database.works.updateSubtitleState(
            providerId: request.providerId,
            externalId: request.externalId,
            subtitlesStatus: 'error',
            subtitlesError: error.message,
          );
          _logger.warning(
            'KeigoSub job submission failed for ${request.externalId}: '
            '${error.message}',
          );
          warnings.add('KeigoSub submission skipped: ${error.message}');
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

  /// Scans `ASMR_DIR` and reconciles discovered folders with `asmr_works`,
  /// matching existing rows by `relative_path` first and then `external_id` so
  /// extension-imported works are not duplicated under `provider_id='local'`.
  Future<int> scanLibrary() async {
    final folders = await asmrImporter.scanWorkFolders();
    final now = formatSqliteUtcTimestamp(DateTime.now());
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
    if (folders.isNotEmpty) {
      jellyfinNotifier.scheduleRefresh();
    }
    return folders.length;
  }
}
