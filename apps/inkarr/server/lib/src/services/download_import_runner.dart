import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/inkarr_models.dart';
import '../pipeline/cbz_packager.dart';
import '../storage/inkarr_database.dart';
import 'library_service.dart';

/// Handles Prowlarr release grabbing, download client polling, cumulative
/// multi-archive extraction, and CBZ import packaging.
final class DownloadImportRunner {
  const DownloadImportRunner({
    required this.database,
    required this.dataDirectory,
    required this.downloadPoller,
    required this.archiveSession,
    required this.libraryService,
    required this.downloadGate,
    required this.packageGate,
    required this.downloadPollDelay,
    required this.maxPollAttempts,
    required this.clock,
    required this.isRequestInactive,
    required this.updateAndNotify,
    required this.maybeAutoHydrateAniList,
    this.maybeSubmitKeigoSub,
  });

  final InkarrDatabase database;
  final Directory dataDirectory;
  final ArrDownloadPoller downloadPoller;
  final ArchiveExtractionSession archiveSession;
  final LibraryService libraryService;
  final ConcurrencyGate downloadGate;
  final ConcurrencyGate packageGate;
  final Duration downloadPollDelay;
  final int maxPollAttempts;
  final DateTime Function() clock;
  final bool Function(String remoteRequestId) isRequestInactive;
  final Future<void> Function({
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
  })
  updateAndNotify;
  final Future<void> Function({
    required String providerId,
    required String externalId,
    required List<String> warnings,
  })
  maybeAutoHydrateAniList;
  final Future<void> Function({
    String? remoteRequestId,
    required FulfillmentRequestPayload request,
    required MangaWorkRecord workRecord,
    required File lastCbzFile,
    required List<String> warnings,
  })?
  maybeSubmitKeigoSub;

  /// Grabs [request.releaseOverride] from Prowlarr and enqueues a
  /// `poll_download` job matching by release title / work code.
  Future<void> grabReleaseOverride({
    required String remoteRequestId,
    required FulfillmentRequestPayload request,
  }) async {
    if (downloadPoller.prowlarrClient == null) {
      throw const TerminalJobError(
        'Release override requires Prowlarr to be configured.',
      );
    }
    await grabMatchedRelease(
      remoteRequestId: remoteRequestId,
      request: request,
      guid: request.releaseOverride!.guid,
      indexerId: request.releaseOverride!.indexerId,
      releaseTitle: request.title,
    );
  }

  /// Grabs a Prowlarr release identified by [guid] and [indexerId] and
  /// enqueues a `poll_download` job matching by [releaseTitle] / work code.
  Future<void> grabMatchedRelease({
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
    // Never store Prowlarr's guid as downloadId; match via releaseTitle / work code.
    database.jobs.enqueue(
      jobType: 'poll_download',
      payload: <String, Object?>{
        'remoteRequestId': remoteRequestId,
        'request': request.toJson(),
        'downloadClient': 'prowlarr',
        'releaseTitle': releaseTitle,
        'pollCount': 0,
      },
      nextRunAt: clock().toUtc().add(downloadPollDelay),
      now: clock(),
      maxAttempts: 60,
    );
  }

  /// Executes one `poll_download` cycle. Returns `true` when rescheduled.
  Future<bool> handlePollDownload(JobRecord job) async {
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
        await _importCompletedDownload(
          remoteRequestId: remoteRequestId,
          request: request,
          localPath: localPath,
        );
        return false;
      case DownloadFailed(:final errorMessage):
        throw TerminalJobError(errorMessage);
      case DownloadProgress(:final progressPercent, :final message):
        final current = database.requests.findById(remoteRequestId);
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
    database.jobs.rescheduleWithPayload(
      job.id,
      payload: nextPayload,
      nextRunAt: clock().toUtc().add(downloadPollDelay),
    );
    return true;
  }

  /// Imports pages directly from a validated subdirectory under [dataDirectory].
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
    await _packageAndComplete(
      remoteRequestId: remoteRequestId,
      request: request,
      sourceDirectory: Directory(safePath),
      isOneshot: request.options['isOneshot'] != false,
    );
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

    if (entityType == FileSystemEntityType.file) {
      if (!ArchiveExtractionSession.isSupportedArchivePath(localPath)) {
        throw TerminalJobError(
          'Completed download file "$localPath" is not a supported archive.',
        );
      }
      await deleteDirectoryBestEffort(extractDir);
      await extractDir.create(recursive: true);
      try {
        await archiveSession.extractAll(
          <File>[File(localPath)],
          extractDir,
          deleteSourceArchives: false,
          assertActive: () => _assertRequestActive(remoteRequestId),
        );
        await _packageAndComplete(
          remoteRequestId: remoteRequestId,
          request: request,
          sourceDirectory: extractDir,
          isOneshot: request.options['isOneshot'] != false,
        );
      } finally {
        await deleteDirectoryBestEffort(extractDir);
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
    await for (final entity in sourceDirectory.list(
      recursive: true,
      followLinks: false,
    )) {
      final type = await FileSystemEntity.type(entity.path, followLinks: false);
      if (type == FileSystemEntityType.link) {
        throw TerminalJobError(
          'Refusing to import symlink inside download directory "${entity.path}".',
        );
      }
      if (type != FileSystemEntityType.file) {
        continue;
      }
      if (ArchiveExtractionSession.isSupportedArchivePath(entity.path)) {
        archiveFiles.add(File(entity.path));
      }
    }

    if (archiveFiles.isNotEmpty) {
      archiveFiles.sort(
        (left, right) => compareNaturalNames(left.path, right.path),
      );
      await deleteDirectoryBestEffort(extractDir);
      await extractDir.create(recursive: true);
      try {
        await archiveSession.extractAll(
          archiveFiles,
          extractDir,
          deleteSourceArchives: false,
          assertActive: () => _assertRequestActive(remoteRequestId),
        );
        if (archiveFiles.length >= 2 && request.options['isOneshot'] != true) {
          await _packageMultiVolumeAndComplete(
            remoteRequestId: remoteRequestId,
            request: request,
            archiveFiles: archiveFiles,
            extractDir: extractDir,
          );
        } else {
          await _packageAndComplete(
            remoteRequestId: remoteRequestId,
            request: request,
            sourceDirectory: extractDir,
            isOneshot: request.options['isOneshot'] != false,
          );
        }
      } finally {
        await deleteDirectoryBestEffort(extractDir);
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

  Future<void> _packageMultiVolumeAndComplete({
    required String remoteRequestId,
    required FulfillmentRequestPayload request,
    required List<File> archiveFiles,
    required Directory extractDir,
  }) async {
    final volumeDirs = <Directory>[];
    await for (final entity in extractDir.list(
      recursive: false,
      followLinks: false,
    )) {
      final type = await FileSystemEntity.type(entity.path, followLinks: false);
      if (type == FileSystemEntityType.directory) {
        volumeDirs.add(Directory(entity.path));
      }
    }
    volumeDirs.sort(
      (left, right) => compareNaturalNames(left.path, right.path),
    );
    if (volumeDirs.length != archiveFiles.length) {
      throw TerminalJobError(
        'Expected ${archiveFiles.length} extracted volume directories, '
        'found ${volumeDirs.length}.',
      );
    }

    final providerId = (request.providerId?.trim().isNotEmpty ?? false)
        ? request.providerId!.trim()
        : 'local';
    final usedLabels = <String>{};
    final warnings = <String>[];
    RecordedCbzPackage? lastResult;

    for (var i = 0; i < volumeDirs.length; i++) {
      if (isRequestInactive(remoteRequestId)) {
        return;
      }
      final baseLabel = sanitizePathSegment(
        ArchiveExtractionSession.archiveStem(archiveFiles[i].path),
        maxBytes: 140,
        fallback: 'Volume ${i + 1}',
      );
      var label = baseLabel;
      var suffix = 2;
      while (!usedLabels.add(label.toLowerCase())) {
        label = '$baseLabel ($suffix)';
        suffix += 1;
      }
      final progress = 70 + ((i / volumeDirs.length) * 20);
      await updateAndNotify(
        remoteRequestId: remoteRequestId,
        status: 'importing',
        progressPercent: progress,
        stage: 'importing',
        message: 'Packaging volume ${i + 1} of ${volumeDirs.length}: $label.',
      );
      if (isRequestInactive(remoteRequestId)) {
        return;
      }
      final result = await packageGate.run<RecordedCbzPackage?>(() async {
        if (isRequestInactive(remoteRequestId)) {
          return null;
        }
        try {
          return await libraryService.packageAndRecord(
            CbzPackageRequest(
              providerId: providerId,
              externalId: request.externalId,
              title: request.title,
              series: request.title,
              chapterLabel: label,
              volumeNumber: i + 1,
              canonicalIds: <String, String>{providerId: request.externalId},
              authors: request.creators,
              tags: request.tags,
              isAdult: request.isAdult || request.options['isAdult'] == true,
              isOneshot: false,
              beforePublish: () => _assertRequestActive(remoteRequestId),
              sourceDirectory: volumeDirs[i],
            ),
          );
        } on ValidationError catch (error) {
          throw TerminalJobError(error.message);
        } on ForbiddenError catch (error) {
          throw TerminalJobError(error.message);
        }
      });
      if (result == null || isRequestInactive(remoteRequestId)) {
        return;
      }
      warnings.addAll(result.warnings);
      lastResult = result;
    }

    if (lastResult == null || isRequestInactive(remoteRequestId)) {
      return;
    }
    await maybeAutoHydrateAniList(
      providerId: lastResult.workRecord.providerId,
      externalId: lastResult.workRecord.externalId,
      warnings: warnings,
    );
    if (isRequestInactive(remoteRequestId)) {
      return;
    }
    if (maybeSubmitKeigoSub != null) {
      await maybeSubmitKeigoSub!(
        remoteRequestId: remoteRequestId,
        request: request,
        workRecord: lastResult.workRecord,
        lastCbzFile: lastResult.cbzFile,
        warnings: warnings,
      );
      if (isRequestInactive(remoteRequestId)) {
        return;
      }
    }
    await updateAndNotify(
      remoteRequestId: remoteRequestId,
      status: 'completed',
      progressPercent: 100,
      stage: 'completed',
      message: warnings.isEmpty
          ? 'Packaged into CBZ library.'
          : 'Packaged with warnings: ${warnings.join('; ')}',
      libraryExternalId: lastResult.workRecord.externalId,
      isAdult: lastResult.workRecord.isAdult,
    );
  }

  Future<void> _packageAndComplete({
    required String remoteRequestId,
    required FulfillmentRequestPayload request,
    required Directory sourceDirectory,
    required bool isOneshot,
  }) async {
    if (isRequestInactive(remoteRequestId)) {
      return;
    }
    final isAdult = request.isAdult || request.options['isAdult'] == true;
    await updateAndNotify(
      remoteRequestId: remoteRequestId,
      status: 'importing',
      progressPercent: 80,
      stage: 'importing',
      message:
          'Validating raster pages, building CBZ, and injecting ComicInfo.xml.',
      isAdult: isAdult,
    );
    final providerId = (request.providerId?.trim().isNotEmpty ?? false)
        ? request.providerId!.trim()
        : 'local';
    final result = await packageGate.run<RecordedCbzPackage?>(() async {
      if (isRequestInactive(remoteRequestId)) {
        return null;
      }
      try {
        return await libraryService.packageAndRecord(
          CbzPackageRequest(
            providerId: providerId,
            externalId: request.externalId,
            title: request.title,
            series: request.title,
            canonicalIds: <String, String>{providerId: request.externalId},
            authors: request.creators,
            tags: request.tags,
            isAdult: request.isAdult || request.options['isAdult'] == true,
            isOneshot: isOneshot,
            beforePublish: () => _assertRequestActive(remoteRequestId),
            sourceDirectory: sourceDirectory,
          ),
        );
      } on ValidationError catch (error) {
        throw TerminalJobError(error.message);
      } on ForbiddenError catch (error) {
        throw TerminalJobError(error.message);
      }
    });
    if (result == null || isRequestInactive(remoteRequestId)) {
      return;
    }
    final warnings = List<String>.from(result.warnings);
    await maybeAutoHydrateAniList(
      providerId: result.workRecord.providerId,
      externalId: result.workRecord.externalId,
      warnings: warnings,
    );
    if (isRequestInactive(remoteRequestId)) {
      return;
    }
    if (maybeSubmitKeigoSub != null) {
      await maybeSubmitKeigoSub!(
        remoteRequestId: remoteRequestId,
        request: request,
        workRecord: result.workRecord,
        lastCbzFile: result.cbzFile,
        warnings: warnings,
      );
      if (isRequestInactive(remoteRequestId)) {
        return;
      }
    }
    await updateAndNotify(
      remoteRequestId: remoteRequestId,
      status: 'completed',
      progressPercent: 100,
      stage: 'completed',
      message: warnings.isEmpty
          ? 'Packaged into CBZ library.'
          : 'Packaged with warnings: ${warnings.join('; ')}',
      libraryExternalId: result.workRecord.externalId,
      isAdult: result.workRecord.isAdult,
    );
  }

  void _assertRequestActive(String remoteRequestId) {
    if (isRequestInactive(remoteRequestId)) {
      throw const ConflictError('Request no longer active.');
    }
  }
}
