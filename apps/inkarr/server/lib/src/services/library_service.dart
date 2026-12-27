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
  });

  final InkarrDatabase database;
  final CbzPackager cbzPackager;
  final LibraryScanner libraryScanner;
  final KomgaNotifier komgaNotifier;

  /// Packages [request] via [cbzPackager], upserts the merged
  /// [MangaWorkRecord] into SQLite, and schedules a debounced Komga scan.
  Future<RecordedCbzPackage> packageAndRecord(CbzPackageRequest request) async {
    final packed = await cbzPackager.packageDirectory(request);
    final existing = database.works.findByKey(
      request.providerId,
      request.externalId,
    );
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
      updatedAt: formatSqliteUtcTimestamp(DateTime.now()),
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

  /// Scans `DOUJINSHI_DIR` and `MANGA_DIR`, upserts discovered works into
  /// `manga_works`, and schedules a single debounced Komga scan when any work
  /// is indexed.
  Future<int> scanLibrary() async {
    final scannedWorks = await libraryScanner.scan();
    for (final scanned in scannedWorks) {
      final existing = database.works.findByKey(
        scanned.providerId,
        scanned.externalId,
      );
      database.works.upsert(
        MangaWorkRecord(
          externalId: scanned.externalId,
          providerId: scanned.providerId,
          canonicalIds: <String, String>{
            ...?existing?.canonicalIds,
            scanned.providerId: scanned.externalId,
            ...scanned.canonicalIds,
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
          updatedAt: formatSqliteUtcTimestamp(DateTime.now()),
        ),
      );
    }
    if (scannedWorks.isNotEmpty) {
      komgaNotifier.scheduleScan();
    }
    return scannedWorks.length;
  }
}
