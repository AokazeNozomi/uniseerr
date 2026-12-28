import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:archive/archive.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/inkarr_models.dart';
import 'cbz_archive.dart';
import 'comicinfo_builder.dart';
import 'library_scanner.dart';

/// Input describing a single CBZ packaging job from a directory of pages.
@immutable
final class CbzPackageRequest {
  const CbzPackageRequest({
    required this.providerId,
    required this.externalId,
    required this.title,
    this.subtitle,
    this.series,
    this.chapterLabel,
    this.chapterNumber,
    this.volumeNumber,
    this.canonicalIds = const <String, String>{},
    this.authors = const <String>[],
    this.artists = const <String>[],
    this.tags = const <String>[],
    this.language,
    this.summary,
    this.webUrl,
    this.year,
    required this.isAdult,
    required this.isOneshot,
    this.existingSeriesFolder,
    this.beforePublish,
    required this.sourceDirectory,
  });

  final String providerId;
  final String externalId;
  final String title;
  final String? subtitle;
  final String? series;
  final String? chapterLabel;
  final String? chapterNumber;
  final int? volumeNumber;
  final Map<String, String> canonicalIds;
  final List<String> authors;
  final List<String> artists;
  final List<String> tags;
  final String? language;
  final String? summary;
  final String? webUrl;
  final int? year;
  final bool isAdult;
  final bool isOneshot;
  final String? existingSeriesFolder;
  final void Function()? beforePublish;
  final Directory sourceDirectory;
}

/// Pure filesystem result emitted after atomically promoting a `.cbz` file.
@immutable
final class CbzPackageResult {
  const CbzPackageResult({
    required this.cbzFile,
    required this.relativePath,
    required this.pageCount,
    required this.totalPages,
    required this.totalChapters,
    this.warnings = const <String>[],
  });

  final File cbzFile;
  final String relativePath;
  final int pageCount;
  final int totalPages;
  final int totalChapters;
  final List<String> warnings;
}

/// Packages magic-byte-verified raster page sets into deterministic `.cbz`
/// archives with embedded `ComicInfo.xml` and promotes them atomically with
/// container-compatible `0664`/`0775` permissions.
final class CbzPackager {
  CbzPackager({
    required this.mangaDirectory,
    required this.doujinshiDirectory,
    Logger? logger,
  }) : _logger = logger ?? Logger('inkarr.packager');

  static const Set<String> _rejectedMarkupExtensions = <String>{
    '.html',
    '.htm',
    '.xhtml',
    '.svg',
    '.svgz',
    '.js',
    '.mjs',
  };
  static final Random _random = Random.secure();

  final Directory mangaDirectory;
  final Directory doujinshiDirectory;
  final Logger _logger;
  final TtlCache<String, ({int modifiedMillis, int sizeBytes, int pageCount})>
  _siblingPageCountCache =
      TtlCache<String, ({int modifiedMillis, int sizeBytes, int pageCount})>(
        maxEntries: 2048,
        defaultTtl: const Duration(hours: 6),
      );

  /// Collects, magic-byte validates, naturally sorts, and packages raster pages
  /// from [request.sourceDirectory] into a deterministic `.cbz` archive.
  ///
  /// Throws [ValidationError] if any image or markup file fails magic-byte
  /// raster validation or if no valid raster pages are found.
  Future<CbzPackageResult> packageDirectory(CbzPackageRequest request) async {
    final source = request.sourceDirectory;
    if (!await source.exists()) {
      throw NotFoundError('Source directory "${source.path}" does not exist.');
    }

    final discoveredPages = <_ValidatedPageSource>[];
    final warnings = <String>[];
    await for (final entity in source.list(
      recursive: true,
      followLinks: false,
    )) {
      final entityType = await FileSystemEntity.type(
        entity.path,
        followLinks: false,
      );
      if (entityType == FileSystemEntityType.link) {
        throw const ForbiddenError(
          'Refusing to package symlink inside manga source directory.',
        );
      }
      if (entityType != FileSystemEntityType.file) {
        continue;
      }
      final baseName = path.basename(entity.path);
      if (baseName.startsWith('.')) {
        continue;
      }
      final extension = path.extension(baseName).toLowerCase();
      if (_rejectedMarkupExtensions.contains(extension)) {
        throw ValidationError(
          'Rejected non-raster file "$baseName" in manga source directory.',
        );
      }

      final file = File(entity.path);
      final headerBytes = await readMagicHeader(file);
      final detected = detectRasterImage(headerBytes);
      if (detected == null) {
        if (rasterImageExtensions.contains(extension)) {
          throw ValidationError(
            'File "$baseName" claims to be an image but failed raster magic-byte verification.',
          );
        }
        // Ignore harmless sidecar metadata files (e.g. readme.txt, ComicInfo.xml).
        if (extension == '.txt' ||
            extension == '.xml' ||
            extension == '.json' ||
            extension == '.nfo') {
          continue;
        }
        warnings.add('Skipped non-raster file "$baseName".');
        continue;
      }

      final relativePath = path.relative(entity.path, from: source.path);
      discoveredPages.add(
        _ValidatedPageSource(
          file: file,
          relativeKey: relativePath.replaceAll(r'\', '/'),
          extension: detected.extension,
        ),
      );
    }

    if (discoveredPages.isEmpty) {
      throw const ValidationError(
        'Source directory contains no valid raster image pages.',
      );
    }

    discoveredPages.sort(
      (left, right) => compareNaturalNames(left.relativeKey, right.relativeKey),
    );

    final targetFile = _computeTargetCbzFile(request);
    final parentDir = targetFile.parent;
    await parentDir.create(recursive: true);
    await applyContainerPermissionsAsync(parentDir.path, isDirectory: true);
    if (request.isOneshot) {
      await applyContainerPermissionsAsync(
        doujinshiDirectory.path,
        isDirectory: true,
      );
    } else {
      await applyContainerPermissionsAsync(
        mangaDirectory.path,
        isDirectory: true,
      );
    }

    final metadata = ComicInfoMetadata(
      title: request.title,
      series: request.series ?? request.title,
      summary: request.summary,
      writers: request.authors,
      pencillers: request.artists,
      tags: request.tags,
      languageIso: request.language,
      pageCount: discoveredPages.length,
      web: request.webUrl,
      isManga: true,
      isAdult: request.isAdult,
      number: request.chapterNumber,
      volume: request.volumeNumber,
      year: request.year,
      canonicalIds: <String, String>{
        request.providerId: request.externalId,
        ...request.canonicalIds,
      },
    );
    final xmlBytes = ComicInfoBuilder.buildXml(metadata);

    final tempName =
        '.${path.basename(targetFile.path)}.${_randomHexToken()}.tmp';
    final tempFile = File(path.join(parentDir.path, tempName));
    var tempCreated = false;
    final width = max(4, discoveredPages.length.toString().length);
    final entries = <({String entryName, String sourcePath})>[
      for (var index = 0; index < discoveredPages.length; index++)
        (
          entryName:
              '${(index + 1).toString().padLeft(width, '0')}${discoveredPages[index].extension}',
          sourcePath: discoveredPages[index].file.path,
        ),
    ];

    try {
      await tempFile.create(exclusive: true);
      tempCreated = true;
      final tempPath = tempFile.path;
      await Isolate.run(() {
        final outputStream = OutputFileStream(tempPath);
        try {
          final encoder = ZipEncoder(streamed: true)..startEncode(outputStream);
          for (final item in entries) {
            final inputStream = InputFileStream(item.sourcePath);
            try {
              final archiveFile = ArchiveFile.stream(
                item.entryName,
                inputStream,
              )..compression = CompressionType.none;
              encoder.add(archiveFile);
            } finally {
              inputStream.closeSync();
            }
          }
          final comicInfoFile = ArchiveFile.string(comicInfoEntryName, xmlBytes)
            ..compression = CompressionType.deflate;
          encoder
            ..add(comicInfoFile)
            ..endEncode();
        } finally {
          outputStream.closeSync();
        }
      });

      await applyContainerPermissionsAsync(
        tempFile.path,
        mode: containerFileMode,
      );
      request.beforePublish?.call();
      final promoted = await tempFile.rename(targetFile.path);

      final rootDir = request.isOneshot ? doujinshiDirectory : mangaDirectory;
      final relativePrefix = request.isOneshot ? 'doujinshi' : 'manga';
      final innerRelative = path
          .relative(promoted.path, from: rootDir.path)
          .replaceAll(r'\', '/');
      final storedRelative = '$relativePrefix/$innerRelative';

      var totalPages = discoveredPages.length;
      var totalChapters = 1;
      if (!request.isOneshot) {
        totalPages = 0;
        totalChapters = 0;
        await for (final entity in parentDir.list(
          recursive: false,
          followLinks: false,
        )) {
          final type = await FileSystemEntity.type(
            entity.path,
            followLinks: false,
          );
          if (type != FileSystemEntityType.file) {
            continue;
          }
          final baseName = path.basename(entity.path);
          if (baseName.startsWith('.') ||
              !baseName.toLowerCase().endsWith('.cbz')) {
            continue;
          }
          final normalizedSiblingPath = path.normalize(entity.path);
          if (normalizedSiblingPath == path.normalize(promoted.path)) {
            final promotedStat = await promoted.stat();
            _siblingPageCountCache.set(normalizedSiblingPath, (
              modifiedMillis: promotedStat.modified.millisecondsSinceEpoch,
              sizeBytes: promotedStat.size,
              pageCount: discoveredPages.length,
            ));
            totalChapters += 1;
            totalPages += discoveredPages.length;
            continue;
          }
          try {
            final siblingFile = File(entity.path);
            final siblingStat = await siblingFile.stat();
            final modifiedMillis = siblingStat.modified.millisecondsSinceEpoch;
            final cached = _siblingPageCountCache.get(normalizedSiblingPath);
            final int pageCount;
            if (cached != null &&
                cached.modifiedMillis == modifiedMillis &&
                cached.sizeBytes == siblingStat.size) {
              pageCount = cached.pageCount;
            } else {
              final summary = await inspectCbzFile(siblingFile);
              pageCount = summary.imagePageCount;
              _siblingPageCountCache.set(normalizedSiblingPath, (
                modifiedMillis: modifiedMillis,
                sizeBytes: siblingStat.size,
                pageCount: pageCount,
              ));
            }
            totalChapters += 1;
            totalPages += pageCount;
          } on DomainError catch (error) {
            _logger.warning(
              'Skipping invalid sibling CBZ "${entity.path}": ${error.message}',
            );
          }
        }
      }
      final recordRelativePath = request.isOneshot
          ? storedRelative
          : '$relativePrefix/${path.basename(parentDir.path)}';

      return CbzPackageResult(
        cbzFile: promoted,
        relativePath: recordRelativePath,
        pageCount: discoveredPages.length,
        totalPages: totalPages,
        totalChapters: totalChapters,
        warnings: warnings,
      );
    } catch (_) {
      if (tempCreated && await tempFile.exists()) {
        try {
          await tempFile.delete();
        } on FileSystemException {
          // Best-effort cleanup.
        }
      }
      rethrow;
    }
  }

  /// Resolves the promoted `.cbz` file(s) belonging to [work] safely within
  /// `DOUJINSHI_DIR` or `MANGA_DIR`, skipping hidden dotfiles and symlinks.
  Future<List<File>> resolveWorkCbzFiles(MangaWorkRecord work) async {
    final resolved = _resolveWorkPath(work);
    final entityType = await FileSystemEntity.type(
      resolved,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.link) {
      throw const ForbiddenError('Refusing to operate on symlinked work path.');
    }
    if (entityType == FileSystemEntityType.file) {
      return <File>[File(resolved)];
    }
    if (entityType == FileSystemEntityType.directory) {
      final files = <({String relativeKey, File file})>[];
      final pendingDirs = <Directory>[Directory(resolved)];
      while (pendingDirs.isNotEmpty) {
        final currentDir = pendingDirs.removeLast();
        await for (final entity in currentDir.list(
          recursive: false,
          followLinks: false,
        )) {
          final baseName = path.basename(entity.path);
          if (baseName.startsWith('.')) {
            continue;
          }
          final childType = await FileSystemEntity.type(
            entity.path,
            followLinks: false,
          );
          if (childType == FileSystemEntityType.link) {
            continue;
          }
          if (childType == FileSystemEntityType.directory) {
            pendingDirs.add(Directory(entity.path));
          } else if (childType == FileSystemEntityType.file &&
              baseName.toLowerCase().endsWith('.cbz')) {
            final relativeKey = path
                .relative(entity.path, from: resolved)
                .replaceAll(r'\', '/');
            files.add((relativeKey: relativeKey, file: File(entity.path)));
          }
        }
      }
      files.sort(
        (left, right) =>
            compareNaturalNames(left.relativeKey, right.relativeKey),
      );
      return files.map((entry) => entry.file).toList(growable: false);
    }
    throw NotFoundError(
      'Promoted library path "${work.relativePath}" missing.',
    );
  }

  /// Returns a direct-child `cover.*` or `folder.*` raster image file inside
  /// [work]'s directory, or `null` when absent or unsafe.
  Future<File?> findLocalFolderCoverFile(
    MangaWorkRecord work, {
    int maxCoverBytes = 10 * 1024 * 1024,
  }) async {
    final resolved = _resolveWorkPath(work);
    final entityType = await FileSystemEntity.type(
      resolved,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.link) {
      throw const ForbiddenError('Refusing to operate on symlinked work path.');
    }
    if (entityType != FileSystemEntityType.directory) {
      return null;
    }
    final candidates = <({bool isCover, String name, File file})>[];
    await for (final entity in Directory(
      resolved,
    ).list(recursive: false, followLinks: false)) {
      final baseName = path.basename(entity.path);
      if (baseName.startsWith('.')) {
        continue;
      }
      final stem = path.basenameWithoutExtension(baseName).toLowerCase();
      if (stem != 'cover' && stem != 'folder') {
        continue;
      }
      final extension = path.extension(baseName).toLowerCase();
      if (!rasterImageExtensions.contains(extension)) {
        continue;
      }
      final childType = await FileSystemEntity.type(
        entity.path,
        followLinks: false,
      );
      if (childType != FileSystemEntityType.file) {
        continue;
      }
      final file = File(entity.path);
      final stat = await file.stat();
      if (stat.size <= 0 || stat.size > maxCoverBytes) {
        continue;
      }
      candidates.add((isCover: stem == 'cover', name: baseName, file: file));
    }
    if (candidates.isEmpty) {
      return null;
    }
    candidates.sort((left, right) {
      if (left.isCover != right.isCover) {
        return left.isCover ? -1 : 1;
      }
      return compareNaturalNames(left.name, right.name);
    });
    return candidates.first.file;
  }

  String _resolveWorkPath(MangaWorkRecord work) {
    final relative = work.relativePath.replaceAll(r'\', '/');
    final Directory root;
    final String innerPath;
    if (relative.startsWith('doujinshi/')) {
      root = doujinshiDirectory;
      innerPath = relative.substring('doujinshi/'.length);
    } else if (relative.startsWith('manga/')) {
      root = mangaDirectory;
      innerPath = relative.substring('manga/'.length);
    } else {
      throw ForbiddenError(
        'Unrecognized library root prefix in "${work.relativePath}".',
      );
    }
    return resolvePathWithinRoot(root, innerPath);
  }

  File _computeTargetCbzFile(CbzPackageRequest request) {
    final safeId = sanitizePathSegment(
      request.externalId,
      maxBytes: 64,
      fallback: 'work',
    );
    if (request.isOneshot) {
      final safeTitle = sanitizePathSegment(
        request.title,
        maxBytes: 110,
        fallback: safeId,
      );
      final fileName = sanitizeFilename(
        '$safeTitle -ID $safeId.cbz',
        fallback: '$safeId.cbz',
      );
      return File(resolvePathWithinRoot(doujinshiDirectory, fileName));
    }
    final existingSeriesFolder = request.existingSeriesFolder?.trim();
    final String seriesFolder;
    if (existingSeriesFolder != null && existingSeriesFolder.isNotEmpty) {
      seriesFolder = validateStrictFilename(existingSeriesFolder);
      resolvePathWithinRoot(mangaDirectory, seriesFolder);
    } else {
      final safeSeries = sanitizePathSegment(
        request.series ?? request.title,
        maxBytes: 110,
        fallback: safeId,
      );
      seriesFolder = sanitizePathSegment(
        '$safeSeries -ID $safeId',
        maxBytes: 180,
        fallback: safeId,
      );
    }
    final chapterName = sanitizeFilename(
      '${request.chapterLabel ?? request.title}.cbz',
      fallback: 'chapter.cbz',
    );
    final resolvedPath = resolvePathWithinRoot(
      mangaDirectory,
      path.posix.join(seriesFolder, chapterName),
    );
    return File(resolvedPath);
  }

  static String _randomHexToken() {
    final bytes = List<int>.generate(8, (_) => _random.nextInt(256));
    return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }
}

final class _ValidatedPageSource {
  const _ValidatedPageSource({
    required this.file,
    required this.relativeKey,
    required this.extension,
  });

  final File file;
  final String relativeKey;
  final String extension;
}
