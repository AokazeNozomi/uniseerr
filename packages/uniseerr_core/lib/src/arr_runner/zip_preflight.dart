import 'dart:typed_data';

import 'package:archive/archive.dart';

import '../errors/domain_errors.dart';
import 'host_policy.dart';

/// Returns `true` when [bytes] begin with a ZIP local, empty-archive, or
/// spanned-archive signature.
bool looksLikeZipArchive(Uint8List bytes) {
  if (bytes.length < 4 || bytes[0] != 0x50 || bytes[1] != 0x4B) {
    return false;
  }
  final byte2 = bytes[2];
  final byte3 = bytes[3];
  return (byte2 == 0x03 && byte3 == 0x04) ||
      (byte2 == 0x05 && byte3 == 0x06) ||
      (byte2 == 0x07 && byte3 == 0x08);
}

/// Validates a ZIP central directory before decoding any entry bodies.
///
/// Rejects encrypted entries, path traversal (`..`), leading slashes,
/// backslashes, Windows drive prefixes, symlinks, non-regular entries whenever
/// `unixMode != 0` (covering Unix, Darwin, and other POSIX modes), duplicate
/// case-insensitive paths, > [maxEntries] entries, and > [maxUncompressedBytes]
/// cumulative uncompressed bytes.
void preflightZipCentralDirectory(
  Uint8List bytes, {
  required int maxEntries,
  required int maxUncompressedBytes,
  String label = 'artifact',
}) {
  if (bytes.isEmpty) {
    throw ValidationError('Empty $label ZIP archive.');
  }
  try {
    final directory = ZipDirectory();
    final inputStream = InputMemoryStream(bytes);
    final seenPaths = <String>{};
    var entryCount = 0;
    var totalUncompressedBytes = 0;

    for (final header in directory.headers(
      inputStream,
      verify: true,
      files: false,
    )) {
      if ((header.generalPurposeBitFlag & 0x1) != 0) {
        throw ForbiddenError(
          'Blocked encrypted entry in $label archive: ${header.filename}',
        );
      }
      final rawName = header.filename;
      final unixMode = header.externalFileAttributes >> 16;
      if (isUnixSymlinkMode(unixMode)) {
        throw ForbiddenError(
          'Blocked symlink entry in $label archive: $rawName',
        );
      }
      if (unixMode != 0 && isUnsupportedUnixFileMode(unixMode)) {
        throw ForbiddenError(
          'Blocked non-regular entry in $label archive: $rawName',
        );
      }

      entryCount += 1;
      if (entryCount > maxEntries) {
        throw ValidationError(
          '$label archive exceeds maximum entry count ($maxEntries).',
        );
      }

      final normalizedPath = validateStrictRelativePath(
        rawName,
        allowTrailingSlash: true,
      );
      if (!seenPaths.add(normalizedPath.toLowerCase())) {
        throw ValidationError(
          'Duplicate entry path in $label archive: $normalizedPath',
        );
      }

      final isDirectory =
          rawName.endsWith('/') ||
          ((header.versionMadeBy >> 8) == 0 &&
              (header.externalFileAttributes & 0x10) != 0) ||
          (unixMode != 0 && (unixMode & 0xF000) == 0x4000);
      if (isDirectory) {
        continue;
      }

      if (header.uncompressedSize < 0 ||
          header.uncompressedSize >
              maxUncompressedBytes - totalUncompressedBytes) {
        throw ValidationError(
          '$label archive exceeds maximum uncompressed size of $maxUncompressedBytes bytes.',
        );
      }
      totalUncompressedBytes += header.uncompressedSize;
    }

    if (directory.filePosition < 0) {
      throw ValidationError('Invalid $label ZIP archive.');
    }
  } on ArchiveException catch (error) {
    throw ValidationError('Invalid $label ZIP archive: ${error.message}');
  }
}
