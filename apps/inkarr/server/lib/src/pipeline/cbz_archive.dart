import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'comicinfo_builder.dart';
import 'library_scanner.dart';

final Random _random = Random.secure();

/// Summary extracted during CBZ inspection.
@immutable
final class CbzInspectionSummary {
  const CbzInspectionSummary({required this.imagePageCount, this.comicInfo});

  final int imagePageCount;
  final ComicInfoMetadata? comicInfo;
}

/// Validates and streams existing entries of [cbzFile] into a sibling temporary
/// archive with a refreshed `ComicInfo.xml`, then atomically replaces [cbzFile]
/// with container-compatible `0664` permissions inside a worker isolate.
Future<File> injectComicInfoIntoCbz(
  File cbzFile,
  ComicInfoMetadata metadata, {
  int maxFiles = defaultMaxCbzFiles,
  int maxUncompressedBytes = defaultMaxCbzUncompressedBytes,
}) async {
  await _rejectSymlinkPathAsync(cbzFile);
  if (!await cbzFile.exists()) {
    throw NotFoundError('CBZ file "${cbzFile.path}" was not found.');
  }

  final xmlBytes = utf8.encode(ComicInfoBuilder.buildXml(metadata));
  final parent = cbzFile.parent;
  await parent.create(recursive: true);
  await applyContainerPermissionsAsync(parent.path, isDirectory: true);

  final tempName = '.${path.basename(cbzFile.path)}.${_randomHexToken()}.tmp';
  final tempFile = File(path.join(parent.path, tempName));
  var tempCreated = false;
  try {
    await tempFile.create(exclusive: true);
    tempCreated = true;
    final cbzPath = cbzFile.path;
    final tempPath = tempFile.path;
    await Isolate.run(
      () => _injectComicInfoInIsolate(
        cbzPath: cbzPath,
        tempPath: tempPath,
        xmlBytes: xmlBytes,
        maxFiles: maxFiles,
        maxUncompressedBytes: maxUncompressedBytes,
      ),
    );
    await applyContainerPermissionsAsync(
      tempFile.path,
      mode: containerFileMode,
    );
    return await tempFile.rename(cbzFile.path);
  } catch (error) {
    if (tempCreated && await tempFile.exists()) {
      try {
        await tempFile.delete();
      } on FileSystemException {
        // Best-effort cleanup of temp file.
      }
    }
    if (error is DomainError) {
      rethrow;
    }
    if (error is ArchiveException) {
      throw ValidationError('Invalid CBZ archive: ${error.message}');
    }
    rethrow;
  }
}

void _injectComicInfoInIsolate({
  required String cbzPath,
  required String tempPath,
  required List<int> xmlBytes,
  required int maxFiles,
  required int maxUncompressedBytes,
}) {
  InputFileStream? inputStream;
  OutputFileStream? outputStream;
  try {
    inputStream = InputFileStream(cbzPath);
    if (inputStream.length <= 0) {
      throw const ValidationError('CBZ archive is empty.');
    }
    preflightZipCentralDirectoryStream(
      inputStream,
      maxFiles: maxFiles,
      maxUncompressedBytes: maxUncompressedBytes,
      label: 'CBZ',
    );
    outputStream = OutputFileStream(tempPath);
    final encoder = ZipEncoder(streamed: true)..startEncode(outputStream);

    final directory = ZipDirectory();
    for (final header in directory.headers(
      inputStream,
      verify: true,
      files: true,
    )) {
      final normalizedPath = validateStrictRelativePath(
        header.filename,
        allowTrailingSlash: true,
      );
      if (normalizedPath.toLowerCase() == comicInfoEntryName.toLowerCase()) {
        continue;
      }
      final zipFile = header.file;
      if (zipFile == null) {
        continue;
      }
      if (_isDirectoryHeader(header)) {
        encoder.add(
          ArchiveFile.directory('$normalizedPath/'),
          autoClose: false,
        );
        continue;
      }
      final entry = ArchiveFile.file(
        normalizedPath,
        zipFile.uncompressedSize,
        zipFile,
      );
      entry.compression = zipFile.compressionMethod;
      entry.crc32 = zipFile.crc32;
      final unixMode = header.externalFileAttributes >> 16;
      if (unixMode != 0) {
        entry.mode = unixMode;
      }
      encoder.add(entry, autoClose: false);
    }

    final comicInfoEntry = ArchiveFile.bytes(comicInfoEntryName, xmlBytes)
      ..compression = CompressionType.deflate;
    encoder
      ..add(comicInfoEntry)
      ..endEncode();
  } finally {
    outputStream?.closeSync();
    inputStream?.closeSync();
  }
}

/// Counts entries and optionally reads bounded `ComicInfo.xml` from [cbzFile]
/// using streaming central-directory inspection inside a worker isolate.
Future<CbzInspectionSummary> inspectCbzFile(
  File cbzFile, {
  int maxFiles = defaultMaxCbzFiles,
  int maxUncompressedBytes = defaultMaxCbzUncompressedBytes,
}) async {
  await _rejectSymlinkPathAsync(cbzFile);
  final cbzPath = cbzFile.path;
  return Isolate.run(
    () => _inspectCbzInIsolate(
      cbzPath: cbzPath,
      maxFiles: maxFiles,
      maxUncompressedBytes: maxUncompressedBytes,
    ),
  );
}

CbzInspectionSummary _inspectCbzInIsolate({
  required String cbzPath,
  required int maxFiles,
  required int maxUncompressedBytes,
}) {
  final inputStream = InputFileStream(cbzPath);
  try {
    if (inputStream.length <= 0) {
      throw const ValidationError('CBZ archive is empty.');
    }
    preflightZipCentralDirectoryStream(
      inputStream,
      maxFiles: maxFiles,
      maxUncompressedBytes: maxUncompressedBytes,
      label: 'CBZ',
    );
    var imagePageCount = 0;
    ComicInfoMetadata? comicInfo;
    final directory = ZipDirectory();
    for (final header in directory.headers(
      inputStream,
      verify: true,
      files: true,
    )) {
      if (_isDirectoryHeader(header)) {
        continue;
      }
      final normalizedPath = validateStrictRelativePath(
        header.filename,
        allowTrailingSlash: true,
      );
      if (normalizedPath.toLowerCase() == comicInfoEntryName.toLowerCase()) {
        if (header.uncompressedSize > maxComicInfoBytes) {
          throw const ValidationError(
            'Embedded ComicInfo.xml exceeds maximum size limit.',
          );
        }
        final zipFile = header.file;
        if (zipFile != null) {
          final output = BoundedMemoryOutputStream(
            remainingBytes: maxComicInfoBytes,
            label: 'ComicInfo.xml',
            onQuotaExceeded: (_) => const ValidationError(
              'Embedded ComicInfo.xml exceeds maximum size limit.',
            ),
          );
          zipFile.decompress(output);
          try {
            final xmlText = utf8.decode(
              output.takeBytes(),
              allowMalformed: false,
            );
            comicInfo = ComicInfoBuilder.parseXml(xmlText);
          } on FormatException {
            comicInfo = null;
          }
        }
        continue;
      }
      if (rasterImageExtensions.contains(
        path.extension(normalizedPath).toLowerCase(),
      )) {
        imagePageCount += 1;
      }
    }
    return CbzInspectionSummary(
      imagePageCount: imagePageCount,
      comicInfo: comicInfo,
    );
  } on ArchiveException catch (error) {
    throw ValidationError('Invalid CBZ archive: ${error.message}');
  } finally {
    inputStream.closeSync();
  }
}

/// Extracts the preferred cover image (`cover.*` / `folder.*` first, then
/// natural-sorted raster page order) from [cbzFile] inside a worker isolate.
///
/// Tries up to the first 3 candidate entries and returns the first byte slice
/// verified by [detectRasterImage], or `null` when none is valid.
Future<Uint8List?> extractCoverImageFromCbz(
  File cbzFile, {
  int maxFiles = defaultMaxCbzFiles,
  int maxUncompressedBytes = defaultMaxCbzUncompressedBytes,
  int maxCoverBytes = 10 * 1024 * 1024,
}) async {
  await _rejectSymlinkPathAsync(cbzFile);
  final cbzPath = cbzFile.path;
  return Isolate.run(
    () => _extractCoverImageInIsolate(
      cbzPath: cbzPath,
      maxFiles: maxFiles,
      maxUncompressedBytes: maxUncompressedBytes,
      maxCoverBytes: maxCoverBytes,
    ),
  );
}

Uint8List? _extractCoverImageInIsolate({
  required String cbzPath,
  required int maxFiles,
  required int maxUncompressedBytes,
  required int maxCoverBytes,
}) {
  final inputStream = InputFileStream(cbzPath);
  try {
    if (inputStream.length <= 0) {
      throw const ValidationError('CBZ archive is empty.');
    }
    preflightZipCentralDirectoryStream(
      inputStream,
      maxFiles: maxFiles,
      maxUncompressedBytes: maxUncompressedBytes,
      label: 'CBZ',
    );
    final candidates =
        <
          ({
            String normalizedPath,
            bool isPreferred,
            int depth,
            ZipFileHeader header,
          })
        >[];
    final directory = ZipDirectory();
    for (final header in directory.headers(
      inputStream,
      verify: true,
      files: true,
    )) {
      if (_isDirectoryHeader(header)) {
        continue;
      }
      final normalizedPath = validateStrictRelativePath(
        header.filename,
        allowTrailingSlash: true,
      );
      if (normalizedPath.split('/').any((segment) => segment.startsWith('.'))) {
        continue;
      }
      final extension = path.posix.extension(normalizedPath).toLowerCase();
      if (!rasterImageExtensions.contains(extension)) {
        continue;
      }
      final baseStem = path.posix
          .basenameWithoutExtension(normalizedPath)
          .toLowerCase();
      final isPreferred = baseStem == 'cover' || baseStem == 'folder';
      final depth = normalizedPath.split('/').length;
      candidates.add((
        normalizedPath: normalizedPath,
        isPreferred: isPreferred,
        depth: depth,
        header: header,
      ));
    }
    if (candidates.isEmpty) {
      return null;
    }
    candidates.sort((left, right) {
      if (left.isPreferred != right.isPreferred) {
        return left.isPreferred ? -1 : 1;
      }
      if (left.isPreferred) {
        final depthCompared = left.depth.compareTo(right.depth);
        if (depthCompared != 0) {
          return depthCompared;
        }
      }
      return compareNaturalNames(left.normalizedPath, right.normalizedPath);
    });

    final limit = candidates.length < 3 ? candidates.length : 3;
    for (var index = 0; index < limit; index++) {
      final candidate = candidates[index];
      final header = candidate.header;
      if (header.uncompressedSize <= 0 ||
          header.uncompressedSize > maxCoverBytes) {
        continue;
      }
      final zipFile = header.file;
      if (zipFile == null) {
        continue;
      }
      final output = BoundedMemoryOutputStream(
        remainingBytes: maxCoverBytes,
        label: 'CBZ cover',
        onQuotaExceeded: (_) => const ValidationError(
          'CBZ cover image exceeds maximum size limit.',
        ),
      );
      try {
        zipFile.decompress(output);
      } on DomainError {
        continue;
      } on ArchiveException {
        continue;
      }
      final bytes = output.takeBytes();
      if (detectRasterImage(bytes) != null) {
        return bytes;
      }
    }
    return null;
  } on ArchiveException catch (error) {
    throw ValidationError('Invalid CBZ archive: ${error.message}');
  } finally {
    inputStream.closeSync();
  }
}

bool _isDirectoryHeader(ZipFileHeader header) {
  final unixMode = header.externalFileAttributes >> 16;
  final fileType = unixMode & 0xF000;
  return header.filename.endsWith('/') ||
      ((header.versionMadeBy >> 8) == 0 &&
          (header.externalFileAttributes & 0x10) != 0) ||
      (unixMode != 0 && fileType == 0x4000);
}

Future<void> _rejectSymlinkPathAsync(File file) async {
  if (await FileSystemEntity.type(file.parent.path, followLinks: false) ==
          FileSystemEntityType.link ||
      await FileSystemEntity.type(file.path, followLinks: false) ==
          FileSystemEntityType.link) {
    throw const ForbiddenError('Refusing to read or write symlinked CBZ path.');
  }
}

String _randomHexToken() {
  final bytes = List<int>.generate(8, (_) => _random.nextInt(256));
  return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
}
