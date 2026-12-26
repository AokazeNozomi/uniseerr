import 'dart:io';
import 'dart:math';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/komga_notifier.dart';
import '../storage/inkarr_database.dart';
import '../storage/inkarr_models.dart';
import 'comicinfo_builder.dart';

/// Compares path/title segments in natural numeric order (e.g. `2` before `10`).
int compareNaturalNames(String left, String right) {
  final pattern = RegExp(r'(\d+|\D+)');
  final leftMatches = pattern
      .allMatches(left.toLowerCase())
      .map((match) => match.group(0)!)
      .toList(growable: false);
  final rightMatches = pattern
      .allMatches(right.toLowerCase())
      .map((match) => match.group(0)!)
      .toList(growable: false);
  final limit = min(leftMatches.length, rightMatches.length);
  for (var index = 0; index < limit; index++) {
    final leftPart = leftMatches[index];
    final rightPart = rightMatches[index];
    if (leftPart == rightPart) {
      continue;
    }
    final leftNumber = BigInt.tryParse(leftPart);
    final rightNumber = BigInt.tryParse(rightPart);
    if (leftNumber != null && rightNumber != null) {
      final compared = leftNumber.compareTo(rightNumber);
      if (compared != 0) {
        return compared;
      }
    }
    return leftPart.compareTo(rightPart);
  }
  return leftMatches.length.compareTo(rightMatches.length);
}

/// Scans `DOUJINSHI_DIR` and `MANGA_DIR` for existing `.cbz` archives and
/// indexes them into `manga_works`.
final class LibraryScanner {
  LibraryScanner({
    required this.mangaDirectory,
    required this.doujinshiDirectory,
    required this.database,
    required this.komgaNotifier,
    Logger? logger,
  }) : _logger = logger ?? Logger('inkarr.scanner');

  static final RegExp _idFilenamePattern = RegExp(
    r'\s-ID\s+([A-Za-z0-9._-]+)$',
    caseSensitive: false,
  );

  final Directory mangaDirectory;
  final Directory doujinshiDirectory;
  final InkarrDatabase database;
  final KomgaNotifier komgaNotifier;
  final Logger _logger;

  /// Scans both `DOUJINSHI_DIR` and `MANGA_DIR` for existing `.cbz` archives.
  Future<int> scanLibrary() async {
    var indexedCount = 0;
    indexedCount += await _scanRoot(
      rootDirectory: doujinshiDirectory,
      prefix: 'doujinshi',
      defaultIsAdult: true,
    );
    indexedCount += await _scanRoot(
      rootDirectory: mangaDirectory,
      prefix: 'manga',
      defaultIsAdult: false,
    );
    if (indexedCount > 0) {
      komgaNotifier.scheduleScan();
    }
    return indexedCount;
  }

  Future<int> _scanRoot({
    required Directory rootDirectory,
    required String prefix,
    required bool defaultIsAdult,
  }) async {
    if (!await rootDirectory.exists()) {
      return 0;
    }
    var count = 0;
    final seriesGroups = <String, List<File>>{};
    await for (final entity in rootDirectory.list(
      recursive: true,
      followLinks: false,
    )) {
      final entityType = await FileSystemEntity.type(
        entity.path,
        followLinks: false,
      );
      if (entityType != FileSystemEntityType.file) {
        continue;
      }
      final relative = path
          .relative(entity.path, from: rootDirectory.path)
          .replaceAll(r'\', '/');
      if (relative.split('/').any((segment) => segment.startsWith('.'))) {
        continue;
      }
      if (!relative.toLowerCase().endsWith('.cbz')) {
        continue;
      }
      if (prefix == 'manga' && relative.contains('/')) {
        final seriesFolder = relative.split('/').first;
        seriesGroups
            .putIfAbsent(seriesFolder, () => <File>[])
            .add(File(entity.path));
      } else {
        final ok = await _indexSingleCbz(
          cbzFile: File(entity.path),
          storedRelativePath: '$prefix/$relative',
          defaultIsAdult: defaultIsAdult,
        );
        if (ok) {
          count += 1;
        }
      }
    }

    for (final entry in seriesGroups.entries) {
      final ok = await _indexSeriesDirectory(
        seriesFolder: entry.key,
        cbzFiles: entry.value,
        storedRelativePath: '$prefix/${entry.key}',
        defaultIsAdult: defaultIsAdult,
      );
      if (ok) {
        count += 1;
      }
    }
    return count;
  }

  Future<bool> _indexSingleCbz({
    required File cbzFile,
    required String storedRelativePath,
    required bool defaultIsAdult,
  }) async {
    final CbzInspectionSummary summary;
    try {
      summary = await inspectCbzFile(cbzFile);
    } on DomainError catch (error) {
      _logger.warning(
        'Skipping invalid CBZ "${cbzFile.path}": ${error.message}',
      );
      return false;
    }

    final stem = path.basenameWithoutExtension(cbzFile.path);
    final extracted = await _parseFilenameIdentity(stem);
    final comicInfo = summary.comicInfo;
    final canonicalIds = <String, String>{
      ...?comicInfo?.canonicalIds,
      if (extracted.identity case final identity?)
        identity.providerId: identity.externalId,
    };
    final providerId =
        extracted.identity?.providerId ??
        (canonicalIds.isNotEmpty ? canonicalIds.keys.first : 'local');
    final externalId =
        extracted.explicitId ??
        extracted.identity?.externalId ??
        canonicalIds[providerId] ??
        sanitizePathSegment(stem, fallback: 'cbz');
    final title = comicInfo?.title ?? extracted.cleanTitle;

    final existing = database.works.findByKey(providerId, externalId);
    database.works.upsert(
      MangaWorkRecord(
        externalId: externalId,
        providerId: providerId,
        canonicalIds: <String, String>{
          ...?existing?.canonicalIds,
          providerId: externalId,
          ...canonicalIds,
        },
        title: title,
        subtitle: existing?.subtitle,
        authors: comicInfo?.writers ?? existing?.authors ?? const <String>[],
        artists: comicInfo?.pencillers ?? existing?.artists ?? const <String>[],
        tags: comicInfo?.tags ?? existing?.tags ?? const <String>[],
        language: comicInfo?.languageIso ?? existing?.language,
        isAdult: comicInfo?.isAdult ?? existing?.isAdult ?? defaultIsAdult,
        relativePath: storedRelativePath,
        pageCount: summary.imagePageCount,
        chapterCount: 1,
        komgaBookId: existing?.komgaBookId,
        komgaSeriesId: existing?.komgaSeriesId,
        hydratedSource: existing?.hydratedSource,
        hydratedExternalId: existing?.hydratedExternalId,
        updatedAt: DateTime.now().toUtc().toIso8601String(),
      ),
    );
    return true;
  }

  Future<bool> _indexSeriesDirectory({
    required String seriesFolder,
    required List<File> cbzFiles,
    required String storedRelativePath,
    required bool defaultIsAdult,
  }) async {
    cbzFiles.sort((left, right) => compareNaturalNames(left.path, right.path));
    var totalPages = 0;
    var validChapters = 0;
    ComicInfoMetadata? primaryInfo;
    for (final file in cbzFiles) {
      try {
        final summary = await inspectCbzFile(file);
        totalPages += summary.imagePageCount;
        validChapters += 1;
        primaryInfo ??= summary.comicInfo;
      } on DomainError catch (error) {
        _logger.warning(
          'Skipping invalid CBZ "${file.path}": ${error.message}',
        );
      }
    }
    if (validChapters == 0) {
      return false;
    }

    final extracted = await _parseFilenameIdentity(seriesFolder);
    final canonicalIds = <String, String>{
      ...?primaryInfo?.canonicalIds,
      if (extracted.identity case final identity?)
        identity.providerId: identity.externalId,
    };
    final providerId =
        extracted.identity?.providerId ??
        (canonicalIds.isNotEmpty ? canonicalIds.keys.first : 'local');
    final externalId =
        extracted.explicitId ??
        extracted.identity?.externalId ??
        canonicalIds[providerId] ??
        sanitizePathSegment(seriesFolder, fallback: 'series');
    final title =
        primaryInfo?.series ?? primaryInfo?.title ?? extracted.cleanTitle;

    final existing = database.works.findByKey(providerId, externalId);
    database.works.upsert(
      MangaWorkRecord(
        externalId: externalId,
        providerId: providerId,
        canonicalIds: <String, String>{
          ...?existing?.canonicalIds,
          providerId: externalId,
          ...canonicalIds,
        },
        title: title,
        subtitle: existing?.subtitle,
        authors: primaryInfo?.writers ?? existing?.authors ?? const <String>[],
        artists:
            primaryInfo?.pencillers ?? existing?.artists ?? const <String>[],
        tags: primaryInfo?.tags ?? existing?.tags ?? const <String>[],
        language: primaryInfo?.languageIso ?? existing?.language,
        isAdult: primaryInfo?.isAdult ?? existing?.isAdult ?? defaultIsAdult,
        relativePath: storedRelativePath,
        pageCount: totalPages,
        chapterCount: validChapters,
        komgaBookId: existing?.komgaBookId,
        komgaSeriesId: existing?.komgaSeriesId,
        hydratedSource: existing?.hydratedSource,
        hydratedExternalId: existing?.hydratedExternalId,
        updatedAt: DateTime.now().toUtc().toIso8601String(),
      ),
    );
    return true;
  }

  static Future<_ParsedFilenameIdentity> _parseFilenameIdentity(
    String stem,
  ) async {
    var working = stem.trim();
    String? explicitId;
    final idMatch = _idFilenamePattern.firstMatch(working);
    if (idMatch != null) {
      explicitId = idMatch.group(1);
      working = working.substring(0, idMatch.start).trim();
    }
    final identity = await ProviderExtension.identify(working);
    return _ParsedFilenameIdentity(
      cleanTitle: working.isEmpty ? stem.trim() : working,
      explicitId: explicitId,
      identity: identity,
    );
  }
}

final class _ParsedFilenameIdentity {
  const _ParsedFilenameIdentity({
    required this.cleanTitle,
    this.explicitId,
    this.identity,
  });

  final String cleanTitle;
  final String? explicitId;
  final ({String providerId, String externalId})? identity;
}
