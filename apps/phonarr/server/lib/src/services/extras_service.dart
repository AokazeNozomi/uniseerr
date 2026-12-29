import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/uniseerr_core.dart';

import '../pipeline/asmr_work_scanner.dart';
import '../storage/phonarr_database.dart';

/// Metadata entry describing a single file inside a work's `_extras/` directory.
@immutable
final class ExtraFileEntry {
  const ExtraFileEntry({
    required this.relativePath,
    required this.name,
    required this.sizeBytes,
    required this.isRasterImage,
    required this.contentType,
  });

  final String relativePath;
  final String name;
  final int sizeBytes;
  final bool isRasterImage;
  final String contentType;

  Map<String, Object?> toJson() => <String, Object?>{
    'relativePath': relativePath,
    'name': name,
    'sizeBytes': sizeBytes,
    'isRasterImage': isRasterImage,
    'contentType': contentType,
  };
}

/// Safe HTTP response payload for serving an `_extras/` file.
@immutable
final class ServedExtraFile {
  const ServedExtraFile({
    required this.bytes,
    required this.contentType,
    required this.contentDisposition,
    required this.isRasterImage,
  });

  final Uint8List bytes;
  final String contentType;
  final String contentDisposition;
  final bool isRasterImage;

  Map<String, String> toHeaders() => <String, String>{
    'content-type': contentType,
    'content-disposition': contentDisposition,
    'x-content-type-options': 'nosniff',
    'content-security-policy': sandboxAssetContentSecurityPolicy,
    'cache-control': 'no-store',
  };
}

/// Lists, safely serves, and exports `_extras/` artwork and booklets as `.cbz`.
final class ExtrasService {
  const ExtrasService({
    required this.asmrDirectory,
    required this.doujinshiDirectory,
    required this.database,
    this.maxSingleExtraBytes = defaultMaxSingleExtraBytes,
    this.maxCbzTotalBytes = defaultMaxCbzTotalBytes,
  });

  static const int defaultMaxSingleExtraBytes = 64 * 1024 * 1024;
  static const int defaultMaxCbzTotalBytes = 256 * 1024 * 1024;

  final Directory asmrDirectory;
  final Directory doujinshiDirectory;
  final PhonarrDatabase database;
  final int maxSingleExtraBytes;
  final int maxCbzTotalBytes;

  /// Lists all non-symlink files inside `<workDir>/_extras/`.
  Future<List<ExtraFileEntry>> listExtras(
    String externalId, {
    String? providerId,
  }) async {
    final extrasDir = await _resolveExtrasDirectory(
      externalId,
      providerId: providerId,
    );
    if (!await extrasDir.exists()) {
      return const <ExtraFileEntry>[];
    }
    final canonicalRoot = path.normalize(
      await extrasDir.resolveSymbolicLinks(),
    );
    final canonicalRootDir = Directory(canonicalRoot);
    final entries = <ExtraFileEntry>[];
    await for (final entity in canonicalRootDir.list(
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
          .relative(path.normalize(entity.path), from: canonicalRoot)
          .replaceAll(r'\', '/');
      final file = File(entity.path);
      final stat = await file.stat();
      final header = await readMagicHeader(file);
      final detected = detectRasterImage(header);
      entries.add(
        ExtraFileEntry(
          relativePath: relative,
          name: path.basename(entity.path),
          sizeBytes: stat.size,
          isRasterImage: detected != null,
          contentType: detected?.mimeType ?? 'application/octet-stream',
        ),
      );
    }
    entries.sort(
      (left, right) => left.relativePath.compareTo(right.relativePath),
    );
    return entries;
  }

  /// Reads an `_extras/` file safely, allowing inline display **only** for
  /// magic-byte-verified raster images (JPEG, PNG, WebP, GIF, BMP).
  ///
  /// All other payloads (including SVG, PDF, HTML, or disguised files) are
  /// returned as `application/octet-stream` with `Content-Disposition: attachment`
  /// and strict sandbox headers.
  Future<ServedExtraFile> readExtraFile(
    String externalId,
    String relativeExtraPath, {
    String? providerId,
  }) async {
    final extrasDir = await _resolveExtrasDirectory(
      externalId,
      providerId: providerId,
    );
    if (!await extrasDir.exists()) {
      throw const NotFoundError('No extras directory exists for this work.');
    }
    final resolvedPath = resolvePathWithinRoot(extrasDir, relativeExtraPath);
    final entityType = await FileSystemEntity.type(
      resolvedPath,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.link) {
      throw const ForbiddenError('Access to symlink is forbidden.');
    }
    if (entityType != FileSystemEntityType.file) {
      throw const NotFoundError('Requested extra file was not found.');
    }
    final file = File(resolvedPath);
    final stat = await file.stat();
    if (stat.size > maxSingleExtraBytes) {
      throw ValidationError(
        'Extra file exceeds maximum allowed size of $maxSingleExtraBytes bytes.',
      );
    }
    final bytes = await readFileBytesBounded(
      file,
      maxBytes: maxSingleExtraBytes,
    );
    if (bytes == null) {
      throw ValidationError(
        'Extra file exceeds maximum allowed size of $maxSingleExtraBytes bytes.',
      );
    }
    final detected = detectRasterImage(bytes);
    if (detected != null) {
      return ServedExtraFile(
        bytes: bytes,
        contentType: detected.mimeType,
        contentDisposition: 'inline',
        isRasterImage: true,
      );
    }
    final safeDownloadName = sanitizeFilename(
      path.basename(resolvedPath),
      fallback: 'extra.bin',
    );
    return ServedExtraFile(
      bytes: bytes,
      contentType: 'application/octet-stream',
      contentDisposition: 'attachment; filename="$safeDownloadName"',
      isRasterImage: false,
    );
  }

  /// Builds a `.cbz` archive containing only magic-byte-verified raster images
  /// from `<workDir>/_extras/`, reading and encoding files directly inside a
  /// background isolate.
  Future<Uint8List> buildExtrasCbzBytes(
    String externalId, {
    String? providerId,
  }) async {
    final extrasDir = await _resolveExtrasDirectory(
      externalId,
      providerId: providerId,
    );
    if (!await extrasDir.exists()) {
      throw const NotFoundError('No extras directory exists for this work.');
    }
    final entries = await listExtras(externalId, providerId: providerId);
    final candidates = <({String relativePath, String absolutePath})>[];
    for (final entry in entries) {
      if (!entry.isRasterImage) {
        continue;
      }
      final resolved = resolvePathWithinRoot(extrasDir, entry.relativePath);
      candidates.add((
        relativePath: entry.relativePath,
        absolutePath: resolved,
      ));
    }
    if (candidates.isEmpty) {
      throw const NotFoundError(
        'No raster image extras are available to export as CBZ.',
      );
    }

    final singleLimit = maxSingleExtraBytes;
    final totalLimit = maxCbzTotalBytes;
    return Isolate.run(() async {
      final archive = Archive();
      var totalBytes = 0;
      var addedCount = 0;
      for (final candidate in candidates) {
        if (await FileSystemEntity.type(
              candidate.absolutePath,
              followLinks: false,
            ) !=
            FileSystemEntityType.file) {
          continue;
        }
        final file = File(candidate.absolutePath);
        final stat = await file.stat();
        if (stat.size > singleLimit) {
          throw ValidationError(
            'Extra file exceeds maximum allowed size of $singleLimit bytes.',
          );
        }
        final remainingLimit = totalLimit - totalBytes;
        if (remainingLimit <= 0 || stat.size > remainingLimit) {
          throw ValidationError(
            'Extras CBZ export exceeds maximum total size of $totalLimit bytes.',
          );
        }
        final readLimit = singleLimit < remainingLimit
            ? singleLimit
            : remainingLimit;
        final bytes = await readFileBytesBounded(file, maxBytes: readLimit);
        if (bytes == null) {
          if (singleLimit <= remainingLimit) {
            throw ValidationError(
              'Extra file exceeds maximum allowed size of $singleLimit bytes.',
            );
          }
          throw ValidationError(
            'Extras CBZ export exceeds maximum total size of $totalLimit bytes.',
          );
        }
        if (detectRasterImage(bytes) == null) {
          continue;
        }
        totalBytes += bytes.length;
        addedCount += 1;
        archive.addFile(ArchiveFile.bytes(candidate.relativePath, bytes));
      }
      if (addedCount == 0) {
        throw const NotFoundError(
          'No raster image extras are available to export as CBZ.',
        );
      }
      return ZipEncoder().encodeBytes(archive);
    });
  }

  /// Atomically writes the exported `.cbz` archive with `0664` permissions into
  /// [doujinshiDirectory], disambiguating colliding filenames with a
  /// deterministic `(providerId, externalId)` suffix.
  Future<File> exportExtrasCbzToDoujinshiDir(
    String externalId, {
    String? providerId,
  }) async {
    final work = database.works.resolveWork(externalId, providerId: providerId);
    if (work == null) {
      throw NotFoundError('Library work "$externalId" was not found.');
    }
    final cbzBytes = await buildExtrasCbzBytes(
      externalId,
      providerId: providerId,
    );
    await doujinshiDirectory.create(recursive: true);
    await applyContainerPermissionsAsync(
      doujinshiDirectory.path,
      isDirectory: true,
    );

    final baseFileName = buildExtrasCbzFileName(
      providerId: work.providerId,
      externalId: work.externalId,
      workCode: work.workCode,
      title: work.title,
    );
    final hasCollision = database.works
        .listOtherIdentities(
          excludeProviderId: work.providerId,
          excludeExternalId: work.externalId,
        )
        .any(
          (other) =>
              buildExtrasCbzFileName(
                providerId: other.providerId,
                externalId: other.externalId,
                workCode: other.workCode,
                title: other.title,
              ).toLowerCase() ==
              baseFileName.toLowerCase(),
        );
    final fileName = hasCollision
        ? buildExtrasCbzFileName(
            providerId: work.providerId,
            externalId: work.externalId,
            workCode: work.workCode,
            title: work.title,
            disambiguate: true,
          )
        : baseFileName;
    final destination = File(
      resolvePathWithinRoot(doujinshiDirectory, fileName),
    );
    return atomicWriteFile(destination, cbzBytes, posixMode: containerFileMode);
  }

  Future<Directory> _resolveExtrasDirectory(
    String externalId, {
    String? providerId,
  }) async {
    final work = database.works.resolveWork(externalId, providerId: providerId);
    if (work == null) {
      throw NotFoundError('Library work "$externalId" was not found.');
    }
    final workPath = resolvePathWithinRoot(asmrDirectory, work.relativePath);
    if (await FileSystemEntity.type(workPath, followLinks: false) ==
        FileSystemEntityType.link) {
      throw const ForbiddenError(
        'Access to symlink work directory is forbidden.',
      );
    }
    final extrasPath = resolvePathWithinRoot(Directory(workPath), '_extras');
    if (await FileSystemEntity.type(extrasPath, followLinks: false) ==
        FileSystemEntityType.link) {
      throw const ForbiddenError(
        'Access to symlink extras directory is forbidden.',
      );
    }
    return Directory(extrasPath);
  }
}
