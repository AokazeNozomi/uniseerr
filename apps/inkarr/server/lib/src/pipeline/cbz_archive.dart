import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/uniseerr_core.dart';

import 'comicinfo_builder.dart';

final RegExp _windowsDrivePrefix = RegExp(r'^[A-Za-z]:');
final Random _random = Random.secure();

const Set<String> _imageExtensions = <String>{
  '.jpg',
  '.jpeg',
  '.png',
  '.webp',
  '.gif',
  '.bmp',
};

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
    _preflightZipEntries(
      inputStream,
      maxFiles: maxFiles,
      maxUncompressedBytes: maxUncompressedBytes,
    );
    outputStream = OutputFileStream(tempPath);
    final encoder = ZipEncoder(streamed: true);
    encoder.startEncode(outputStream);

    final directory = ZipDirectory();
    for (final header in directory.headers(
      inputStream,
      verify: true,
      files: true,
    )) {
      final normalizedPath = _validateStrictZipEntryPath(header.filename);
      if (normalizedPath.toLowerCase() == comicInfoEntryName.toLowerCase()) {
        continue;
      }
      final zipFile = header.file;
      if (zipFile == null) {
        continue;
      }
      if (_isDirectoryHeader(header)) {
        final dirEntry = ArchiveFile.directory('$normalizedPath/');
        encoder.add(dirEntry, autoClose: false);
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
    encoder.add(comicInfoEntry);
    encoder.endEncode();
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
    final preflight = _preflightZipEntries(
      inputStream,
      maxFiles: maxFiles,
      maxUncompressedBytes: maxUncompressedBytes,
    );
    ComicInfoMetadata? comicInfo;
    if (preflight.hasComicInfo) {
      final directory = ZipDirectory();
      for (final header in directory.headers(
        inputStream,
        verify: true,
        files: true,
      )) {
        final normalizedPath = _validateStrictZipEntryPath(header.filename);
        if (normalizedPath.toLowerCase() != comicInfoEntryName.toLowerCase()) {
          continue;
        }
        if (header.uncompressedSize > maxComicInfoBytes) {
          throw const ValidationError(
            'Embedded ComicInfo.xml exceeds maximum size limit.',
          );
        }
        final zipFile = header.file;
        if (zipFile != null) {
          final output = _BoundedOutputMemoryStream(maxComicInfoBytes);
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
        break;
      }
    }
    return CbzInspectionSummary(
      imagePageCount: preflight.imagePageCount,
      comicInfo: comicInfo,
    );
  } on ArchiveException catch (error) {
    throw ValidationError('Invalid CBZ archive: ${error.message}');
  } finally {
    inputStream.closeSync();
  }
}

final class _PreflightResult {
  const _PreflightResult({
    required this.imagePageCount,
    required this.hasComicInfo,
  });

  final int imagePageCount;
  final bool hasComicInfo;
}

_PreflightResult _preflightZipEntries(
  InputFileStream inputStream, {
  required int maxFiles,
  required int maxUncompressedBytes,
}) {
  if (inputStream.length <= 0) {
    throw const ValidationError('CBZ archive is empty.');
  }
  final directory = ZipDirectory();
  final seenPaths = <String>{};
  var entryCount = 0;
  var totalUncompressedBytes = 0;
  var imagePageCount = 0;
  var hasComicInfo = false;

  for (final header in directory.headers(
    inputStream,
    verify: true,
    files: false,
  )) {
    if ((header.generalPurposeBitFlag & ZipEncoder.fileEncryptionBit) != 0) {
      throw ForbiddenError(
        'Encrypted entries are forbidden in CBZ archive: ${header.filename}',
      );
    }
    final unixMode = header.externalFileAttributes >> 16;
    final fileType = unixMode & 0xF000;
    if (fileType == 0xA000) {
      throw ForbiddenError(
        'Blocked symlink entry in CBZ archive: ${header.filename}',
      );
    }
    if (unixMode != 0 &&
        fileType != 0 &&
        fileType != 0x8000 &&
        fileType != 0x4000) {
      throw ForbiddenError(
        'Blocked non-regular entry in CBZ archive: ${header.filename}',
      );
    }

    final normalizedPath = _validateStrictZipEntryPath(header.filename);
    if (!seenPaths.add(normalizedPath.toLowerCase())) {
      throw ValidationError(
        'Duplicate entry path in CBZ archive: $normalizedPath',
      );
    }

    entryCount += 1;
    if (entryCount > maxFiles) {
      throw ValidationError(
        'CBZ archive exceeds maximum entry count ($maxFiles).',
      );
    }

    if (_isDirectoryHeader(header)) {
      continue;
    }
    if (header.uncompressedSize < 0 ||
        header.uncompressedSize >
            maxUncompressedBytes - totalUncompressedBytes) {
      throw ValidationError(
        'CBZ archive exceeds maximum uncompressed size ($maxUncompressedBytes bytes).',
      );
    }
    totalUncompressedBytes += header.uncompressedSize;

    if (normalizedPath.toLowerCase() == comicInfoEntryName.toLowerCase()) {
      hasComicInfo = true;
    } else if (_imageExtensions.contains(
      path.extension(normalizedPath).toLowerCase(),
    )) {
      imagePageCount += 1;
    }
  }

  if (directory.filePosition < 0) {
    throw const ValidationError('File is not a valid ZIP/CBZ archive.');
  }

  return _PreflightResult(
    imagePageCount: imagePageCount,
    hasComicInfo: hasComicInfo,
  );
}

bool _isDirectoryHeader(ZipFileHeader header) {
  final unixMode = header.externalFileAttributes >> 16;
  final fileType = unixMode & 0xF000;
  return header.filename.endsWith('/') ||
      ((header.versionMadeBy >> 8) == 0 &&
          (header.externalFileAttributes & 0x10) != 0) ||
      (unixMode != 0 && fileType == 0x4000);
}

String _validateStrictZipEntryPath(String rawPath) {
  if (rawPath.isEmpty || _containsControlCharacters(rawPath)) {
    throw ForbiddenError('Invalid relative path in CBZ archive: "$rawPath".');
  }
  if (rawPath.contains(r'\')) {
    throw ForbiddenError(
      'Backslashes are forbidden in CBZ archive path: "$rawPath".',
    );
  }
  if (rawPath.startsWith('/') || _windowsDrivePrefix.hasMatch(rawPath)) {
    throw ForbiddenError(
      'Absolute paths are forbidden in CBZ archive: "$rawPath".',
    );
  }
  var candidate = rawPath;
  if (candidate.endsWith('/')) {
    candidate = candidate.substring(0, candidate.length - 1);
    if (candidate.isEmpty) {
      throw ForbiddenError('Invalid empty path in CBZ archive: "$rawPath".');
    }
  }
  for (final segment in candidate.split('/')) {
    if (segment.isEmpty || segment == '.' || segment == '..') {
      throw ForbiddenError('Unsafe path segment in CBZ archive: "$rawPath".');
    }
  }
  return candidate;
}

Future<void> _rejectSymlinkPathAsync(File file) async {
  if (await FileSystemEntity.type(file.parent.path, followLinks: false) ==
          FileSystemEntityType.link ||
      await FileSystemEntity.type(file.path, followLinks: false) ==
          FileSystemEntityType.link) {
    throw const ForbiddenError('Refusing to read or write symlinked CBZ path.');
  }
}

bool _containsControlCharacters(String value) {
  for (var index = 0; index < value.length; index++) {
    final codeUnit = value.codeUnitAt(index);
    if (codeUnit < 0x20 || codeUnit == 0x7F) {
      return true;
    }
  }
  return false;
}

String _randomHexToken() {
  final bytes = List<int>.generate(8, (_) => _random.nextInt(256));
  return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
}

final class _BoundedOutputMemoryStream extends OutputStream {
  _BoundedOutputMemoryStream(this.maxBytes)
    : super(byteOrder: ByteOrder.littleEndian);

  final int maxBytes;
  final BytesBuilder _builder = BytesBuilder(copy: false);
  int _written = 0;

  void _reserve(int count) {
    if (count < 0 || count > maxBytes - _written) {
      throw const ValidationError(
        'Embedded ComicInfo.xml exceeds maximum size limit.',
      );
    }
    _written += count;
  }

  Uint8List takeBytes() => _builder.takeBytes();

  @override
  int get length => _written;

  @override
  void clear() {
    _builder.clear();
    _written = 0;
  }

  @override
  void flush() {}

  @override
  void writeByte(int value) {
    _reserve(1);
    _builder.addByte(value);
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    final count = length ?? bytes.length;
    _reserve(count);
    if (count == bytes.length) {
      _builder.add(bytes);
    } else {
      _builder.add(bytes.sublist(0, count));
    }
  }

  @override
  void writeRange(Uint8List bytes, int start, int end) {
    final count = end - start;
    _reserve(count);
    _builder.add(Uint8List.sublistView(bytes, start, end));
  }

  @override
  void writeStream(InputStream stream) {
    _reserve(stream.length);
    _builder.add(stream.toUint8List());
  }

  @override
  Uint8List subset(int start, [int? end]) {
    final snapshot = _builder.toBytes();
    return Uint8List.sublistView(snapshot, start, end);
  }
}
