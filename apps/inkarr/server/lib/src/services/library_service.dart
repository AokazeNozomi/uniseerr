import 'dart:io';

import 'package:meta/meta.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/komga_notifier.dart';
import '../domain/inkarr_models.dart';
import '../pipeline/cbz_packager.dart';
import '../pipeline/library_scanner.dart';
import '../storage/inkarr_database.dart';

/// Packaged CBZ artifact paired with its persisted [MangaWorkRecord].
@immutable
final class RecordedCbzPackage {
  const RecordedCbzPackage({
    required this.workRecord,
    required this.cbzFile,
    required this.pageCount,
    this.warnings = const <String>[],
  });

  final MangaWorkRecord workRecord;
  final File cbzFile;
  final int pageCount;
  final List<String> warnings;
}

/// Single owner of Inkarr library persistence, CBZ packaging orchestration,
/// filesystem library rescans, and Komga scan notifications.
final class LibraryService {
  const LibraryService({
    required this.database,
    required this.cbzPackager,
    required this.libraryScanner,
    required this.komgaNotifier,
    this.clock,
  });

  final InkarrDatabase database;
  final CbzPackager cbzPackager;
  final LibraryScanner libraryScanner;
  final KomgaNotifier komgaNotifier;
  final DateTime Function()? clock;

  DateTime _now() => (clock ?? DateTime.now)();

  /// Packages [request] via [cbzPackager], upserts the merged
  /// [MangaWorkRecord] into SQLite, and schedules a debounced Komga scan.
  Future<RecordedCbzPackage> packageAndRecord(CbzPackageRequest request) async {
    final existing = database.works.findByKey(
      request.providerId,
      request.externalId,
    );
    var effectiveRequest = request;
    if (!request.isOneshot &&
        request.existingSeriesFolder == null &&
        existing != null &&
        existing.relativePath.startsWith('manga/')) {
      final existingFolder = existing.relativePath.substring('manga/'.length);
      if (existingFolder.isNotEmpty &&
          existingFolder != '.' &&
          existingFolder != '..' &&
          !existingFolder.contains('/') &&
          !existingFolder.contains(r'\')) {
        String? candidatePath;
        try {
          candidatePath = resolvePathWithinRoot(
            cbzPackager.mangaDirectory,
            existingFolder,
          );
        } on ForbiddenError {
          candidatePath = null;
        }
        if (candidatePath != null) {
          final existingType = await FileSystemEntity.type(
            candidatePath,
            followLinks: false,
          );
          final canReuse =
              existingType == FileSystemEntityType.directory ||
              (existingType == FileSystemEntityType.notFound &&
                  !existingFolder.toLowerCase().endsWith('.cbz'));
          if (canReuse) {
            effectiveRequest = CbzPackageRequest(
              providerId: request.providerId,
              externalId: request.externalId,
              title: request.title,
              subtitle: request.subtitle,
              series: request.series,
              chapterLabel: request.chapterLabel,
              chapterNumber: request.chapterNumber,
              volumeNumber: request.volumeNumber,
              canonicalIds: request.canonicalIds,
              authors: request.authors,
              artists: request.artists,
              tags: request.tags,
              language: request.language,
              summary: request.summary,
              webUrl: request.webUrl,
              year: request.year,
              isAdult: request.isAdult,
              isOneshot: request.isOneshot,
              existingSeriesFolder: existingFolder,
              beforePublish: request.beforePublish,
              sourceDirectory: request.sourceDirectory,
            );
          }
        }
      }
    }
    final packed = await cbzPackager.packageDirectory(effectiveRequest);
    final record = MangaWorkRecord(
      externalId: request.externalId,
      providerId: request.providerId,
      canonicalIds: <String, String>{
        ...?existing?.canonicalIds,
        request.providerId: request.externalId,
        ...request.canonicalIds,
      },
      title: request.title,
      subtitle: request.subtitle ?? existing?.subtitle,
      authors: request.authors.isNotEmpty
          ? request.authors
          : (existing?.authors ?? const <String>[]),
      artists: request.artists.isNotEmpty
          ? request.artists
          : (existing?.artists ?? const <String>[]),
      tags: request.tags.isNotEmpty
          ? request.tags
          : (existing?.tags ?? const <String>[]),
      language: request.language ?? existing?.language,
      isAdult: request.isAdult,
      relativePath: packed.relativePath,
      pageCount: packed.totalPages,
      chapterCount: packed.totalChapters,
      komgaBookId: existing?.komgaBookId,
      komgaSeriesId: existing?.komgaSeriesId,
      hydratedSource: existing?.hydratedSource,
      hydratedExternalId: existing?.hydratedExternalId,
      coverRef: existing?.coverRef,
      updatedAt: formatSqliteUtcTimestamp(_now()),
    );
    database.works.upsert(record);
    komgaNotifier.scheduleScan();
    return RecordedCbzPackage(
      workRecord: record,
      cbzFile: packed.cbzFile,
      pageCount: packed.pageCount,
      warnings: packed.warnings,
    );
  }

  /// Scans `DOUJINSHI_DIR` and `MANGA_DIR`, reconciles discovered works against
  /// existing rows by `relative_path` before falling back to `(provider_id,
  /// external_id)`, upserts them into `manga_works`, prunes stale `manga/`
  /// container rows strictly superseded by nested works, and schedules a single
  /// debounced Komga scan when any work is indexed.
  Future<int> scanLibrary() async {
    final scannedWorks = await libraryScanner.scan();
    if (scannedWorks.isEmpty) {
      return 0;
    }
    final scannedPaths = <String>{};
    final containerPrefixes = <String>{};
    final updatedAt = formatSqliteUtcTimestamp(_now());

    database.manager.runInImmediateTransaction((sqliteDb) {
      for (final scanned in scannedWorks) {
        scannedPaths.add(scanned.relativePath);
        if (scanned.relativePath.startsWith('manga/')) {
          var slashIndex = scanned.relativePath.lastIndexOf('/');
          while (slashIndex > 'manga'.length) {
            containerPrefixes.add(
              scanned.relativePath.substring(0, slashIndex),
            );
            slashIndex = scanned.relativePath.lastIndexOf('/', slashIndex - 1);
          }
        }
        final existingByPath = database.works.findByRelativePath(
          scanned.relativePath,
        );
        final existing =
            existingByPath ??
            database.works.findByKey(scanned.providerId, scanned.externalId);
        final resolvedProviderId =
            existingByPath?.providerId ?? scanned.providerId;
        final resolvedExternalId =
            existingByPath?.externalId ?? scanned.externalId;
        database.works.upsert(
          MangaWorkRecord(
            externalId: resolvedExternalId,
            providerId: resolvedProviderId,
            canonicalIds: <String, String>{
              ...?existing?.canonicalIds,
              ...scanned.canonicalIds,
              resolvedProviderId: resolvedExternalId,
            },
            title: scanned.title,
            subtitle: existing?.subtitle,
            authors: scanned.authors ?? existing?.authors ?? const <String>[],
            artists: scanned.artists ?? existing?.artists ?? const <String>[],
            tags: scanned.tags ?? existing?.tags ?? const <String>[],
            language: scanned.language ?? existing?.language,
            isAdult:
                scanned.isAdult ?? existing?.isAdult ?? scanned.defaultIsAdult,
            relativePath: scanned.relativePath,
            pageCount: scanned.pageCount,
            chapterCount: scanned.chapterCount,
            komgaBookId: existing?.komgaBookId,
            komgaSeriesId: existing?.komgaSeriesId,
            hydratedSource: existing?.hydratedSource,
            hydratedExternalId: existing?.hydratedExternalId,
            coverRef: existing?.coverRef,
            updatedAt: updatedAt,
          ),
        );
      }

      if (containerPrefixes.isNotEmpty) {
        final existingMangaRows = sqliteDb.select(
          'SELECT provider_id, external_id, relative_path FROM manga_works '
          "WHERE relative_path LIKE 'manga/%';",
        );
        for (final row in existingMangaRows) {
          final existingPath = row['relative_path'] as String;
          if (!existingPath.startsWith('manga/') ||
              scannedPaths.contains(existingPath) ||
              !containerPrefixes.contains(existingPath)) {
            continue;
          }
          sqliteDb.execute(
            'DELETE FROM manga_works WHERE provider_id = ? AND external_id = ?;',
            <Object?>[row['provider_id'], row['external_id']],
          );
        }
      }
    });

    komgaNotifier.scheduleScan();
    return scannedWorks.length;
  }
}
