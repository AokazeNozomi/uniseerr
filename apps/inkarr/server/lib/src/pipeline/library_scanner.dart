import 'dart:io';
import 'dart:math';

import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'cbz_archive.dart';
import 'comicinfo_builder.dart';

final RegExp _naturalNamePattern = RegExp(r'(\d+|\D+)');

/// Pure filesystem description of a discovered `.cbz` work or series directory.
@immutable
final class ScannedLibraryWork {
  const ScannedLibraryWork({
    required this.externalId,
    required this.providerId,
    required this.canonicalIds,
    required this.title,
    this.authors,
    this.artists,
    this.tags,
    this.language,
    this.isAdult,
    required this.defaultIsAdult,
    required this.relativePath,
    required this.pageCount,
    required this.chapterCount,
  });

  final String externalId;
  final String providerId;
  final Map<String, String> canonicalIds;
  final String title;
  final List<String>? authors;
  final List<String>? artists;
  final List<String>? tags;
  final String? language;
  final bool? isAdult;
  final bool defaultIsAdult;
  final String relativePath;
  final int pageCount;
  final int chapterCount;
}

/// Compares path/title segments in natural numeric order (e.g. `2` before `10`).
int compareNaturalNames(String left, String right) {
  final leftMatches = _naturalNamePattern
      .allMatches(left.toLowerCase())
      .map((match) => match.group(0)!)
      .toList(growable: false);
  final rightMatches = _naturalNamePattern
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

/// Pure filesystem scanner inspecting `DOUJINSHI_DIR` and `MANGA_DIR` for
/// valid `.cbz` archives without touching SQLite or external services.
final class LibraryScanner {
  LibraryScanner({
    required this.mangaDirectory,
    required this.doujinshiDirectory,
    Logger? logger,
  }) : _logger = logger ?? Logger('inkarr.scanner');

  static final RegExp _idFilenamePattern = RegExp(
    r'\s-ID\s+([A-Za-z0-9._-]+)$',
    caseSensitive: false,
  );

  final Directory mangaDirectory;
  final Directory doujinshiDirectory;
  final Logger _logger;

  /// Scans both `DOUJINSHI_DIR` and `MANGA_DIR` for valid `.cbz` archives.
  Future<List<ScannedLibraryWork>> scan() async {
    final works = <ScannedLibraryWork>[];
    works.addAll(
      await _scanRoot(
        rootDirectory: doujinshiDirectory,
        prefix: 'doujinshi',
        defaultIsAdult: true,
      ),
    );
    works.addAll(
      await _scanRoot(
        rootDirectory: mangaDirectory,
        prefix: 'manga',
        defaultIsAdult: false,
      ),
    );
    return List<ScannedLibraryWork>.unmodifiable(
      _disambiguateDuplicateLocalIds(works),
    );
  }

  static List<ScannedLibraryWork> _disambiguateDuplicateLocalIds(
    List<ScannedLibraryWork> works,
  ) {
    final localIdCounts = <String, int>{};
    for (final work in works) {
      if (work.providerId == 'local') {
        localIdCounts[work.externalId] =
            (localIdCounts[work.externalId] ?? 0) + 1;
      }
    }
    if (!localIdCounts.values.any((count) => count > 1)) {
      return works;
    }
    return works
        .map((work) {
          if (work.providerId != 'local' ||
              (localIdCounts[work.externalId] ?? 0) <= 1) {
            return work;
          }
          final suffix = sha256Hex(work.relativePath).substring(0, 8);
          final disambiguatedId = '${work.externalId}-$suffix';
          final updatedCanonicalIds = work.canonicalIds.containsKey('local')
              ? <String, String>{...work.canonicalIds, 'local': disambiguatedId}
              : work.canonicalIds;
          return ScannedLibraryWork(
            externalId: disambiguatedId,
            providerId: work.providerId,
            canonicalIds: updatedCanonicalIds,
            title: work.title,
            authors: work.authors,
            artists: work.artists,
            tags: work.tags,
            language: work.language,
            isAdult: work.isAdult,
            defaultIsAdult: work.defaultIsAdult,
            relativePath: work.relativePath,
            pageCount: work.pageCount,
            chapterCount: work.chapterCount,
          );
        })
        .toList(growable: false);
  }

  Future<List<ScannedLibraryWork>> _scanRoot({
    required Directory rootDirectory,
    required String prefix,
    required bool defaultIsAdult,
  }) async {
    if (!await rootDirectory.exists()) {
      return const <ScannedLibraryWork>[];
    }
    final discovered = <ScannedLibraryWork>[];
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
        final seriesDirPath = path.posix.dirname(relative);
        seriesGroups
            .putIfAbsent(seriesDirPath, () => <File>[])
            .add(File(entity.path));
      } else {
        final work = await _inspectSingleCbz(
          cbzFile: File(entity.path),
          storedRelativePath: '$prefix/$relative',
          defaultIsAdult: defaultIsAdult,
        );
        if (work != null) {
          discovered.add(work);
        }
      }
    }

    for (final entry in seriesGroups.entries) {
      final work = await _inspectSeriesDirectory(
        seriesFolder: path.posix.basename(entry.key),
        cbzFiles: entry.value,
        storedRelativePath: '$prefix/${entry.key}',
        defaultIsAdult: defaultIsAdult,
      );
      if (work != null) {
        discovered.add(work);
      }
    }
    return discovered;
  }

  Future<ScannedLibraryWork?> _inspectSingleCbz({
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
      return null;
    }

    final stem = path.basenameWithoutExtension(cbzFile.path);
    final extracted = _parseFilenameIdentity(stem);
    final comicInfo = summary.comicInfo;
    final resolved = _resolveScannedIdentity(
      extracted: extracted,
      comicInfo: comicInfo,
      fallbackName: stem,
      fallbackSlug: 'cbz',
    );
    final title = comicInfo?.title ?? extracted.cleanTitle;

    return ScannedLibraryWork(
      externalId: resolved.externalId,
      providerId: resolved.providerId,
      canonicalIds: resolved.canonicalIds,
      title: title,
      authors: comicInfo?.writers,
      artists: comicInfo?.pencillers,
      tags: comicInfo?.tags,
      language: comicInfo?.languageIso,
      isAdult: comicInfo?.isAdult,
      defaultIsAdult: defaultIsAdult,
      relativePath: storedRelativePath,
      pageCount: summary.imagePageCount,
      chapterCount: 1,
    );
  }

  Future<ScannedLibraryWork?> _inspectSeriesDirectory({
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
      return null;
    }

    final extracted = _parseFilenameIdentity(seriesFolder);
    final resolved = _resolveScannedIdentity(
      extracted: extracted,
      comicInfo: primaryInfo,
      fallbackName: seriesFolder,
      fallbackSlug: 'series',
    );
    final title =
        primaryInfo?.series ?? primaryInfo?.title ?? extracted.cleanTitle;

    return ScannedLibraryWork(
      externalId: resolved.externalId,
      providerId: resolved.providerId,
      canonicalIds: resolved.canonicalIds,
      title: title,
      authors: primaryInfo?.writers,
      artists: primaryInfo?.pencillers,
      tags: primaryInfo?.tags,
      language: primaryInfo?.languageIso,
      isAdult: primaryInfo?.isAdult,
      defaultIsAdult: defaultIsAdult,
      relativePath: storedRelativePath,
      pageCount: totalPages,
      chapterCount: validChapters,
    );
  }

  static ({
    String providerId,
    String externalId,
    Map<String, String> canonicalIds,
  })
  _resolveScannedIdentity({
    required _ParsedFilenameIdentity extracted,
    required ComicInfoMetadata? comicInfo,
    required String fallbackName,
    required String fallbackSlug,
  }) {
    final canonicalIds = <String, String>{
      ...?comicInfo?.canonicalIds,
      if (extracted.identity case final identity?)
        identity.providerId: identity.externalId,
    };
    // Never pair an unrelated ComicInfo canonical provider with an explicit
    // filename -ID suffix; only adopt a provider whose canonical ID matches
    // the explicit ID (preferring non-'local' if multiple entries match).
    final String providerId;
    if (extracted.identity != null) {
      providerId = extracted.identity!.providerId;
    } else if (extracted.explicitId != null) {
      String? matchedProvider;
      for (final entry in canonicalIds.entries) {
        if (entry.value != extracted.explicitId) {
          continue;
        }
        if (entry.key != 'local') {
          matchedProvider = entry.key;
          break;
        }
        matchedProvider ??= entry.key;
      }
      providerId = matchedProvider ?? 'local';
    } else {
      providerId = canonicalIds.isNotEmpty ? canonicalIds.keys.first : 'local';
    }
    final externalId =
        extracted.explicitId ??
        extracted.identity?.externalId ??
        canonicalIds[providerId] ??
        sanitizePathSegment(fallbackName, fallback: fallbackSlug);
    return (
      providerId: providerId,
      externalId: externalId,
      canonicalIds: canonicalIds,
    );
  }

  static _ParsedFilenameIdentity _parseFilenameIdentity(String stem) {
    var working = stem.trim();
    String? explicitId;
    final idMatch = _idFilenamePattern.firstMatch(working);
    if (idMatch != null) {
      explicitId = idMatch.group(1);
      working = working.substring(0, idMatch.start).trim();
    }
    final workCode = extractWorkCode(working);
    final identity = workCode != null
        ? (providerId: 'local', externalId: workCode)
        : null;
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
