import 'dart:typed_data';

import 'package:archive/archive.dart';

import '../errors/domain_errors.dart';
import 'path_safety.dart';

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

/// Validates a ZIP central directory from in-memory [bytes] before decoding any
/// entry bodies.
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
  DomainError Function(String message)? onQuotaExceeded,
}) {
  if (bytes.isEmpty) {
    throw ValidationError('Empty $label ZIP archive.');
  }
  preflightZipCentralDirectoryStream(
    InputMemoryStream(bytes),
    maxEntries: maxEntries,
    maxUncompressedBytes: maxUncompressedBytes,
    label: label,
    onQuotaExceeded: onQuotaExceeded,
  );
}

/// Validates a ZIP central directory from [inputStream] before decoding any
/// entry bodies.
///
/// When [maxEntries] is provided, limits total entry count (including
/// directories). When [maxFiles] is provided, limits non-directory file count.
void preflightZipCentralDirectoryStream(
  InputStream inputStream, {
  int? maxEntries,
  int? maxFiles,
  required int maxUncompressedBytes,
  String label = 'artifact',
  DomainError Function(String message)? onQuotaExceeded,
  String Function(String rawPath)? normalizeEntryPath,
  bool allowBackslashDirectories = false,
}) {
  final quotaError = onQuotaExceeded ?? ValidationError.new;
  try {
    final directory = ZipDirectory();
    final seenPaths = <String>{};
    var entryCount = 0;
    var fileCount = 0;
    var totalUncompressedBytes = 0;

    for (final header in directory.headers(
      inputStream,
      verify: true,
      files: false,
    )) {
      if ((header.generalPurposeBitFlag & 0x41) != 0) {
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
      if (maxEntries != null && entryCount > maxEntries) {
        throw quotaError(
          '$label archive exceeds maximum entry count ($maxEntries).',
        );
      }

      final normalizedPath = normalizeEntryPath != null
          ? normalizeEntryPath(rawName)
          : validateStrictRelativePath(rawName, allowTrailingSlash: true);
      if (!seenPaths.add(normalizedPath.toLowerCase())) {
        throw ValidationError(
          'Duplicate entry path in $label archive: $normalizedPath',
        );
      }

      final isDirectory =
          rawName.endsWith('/') ||
          (allowBackslashDirectories && rawName.endsWith(r'\')) ||
          ((header.versionMadeBy >> 8) == 0 &&
              (header.externalFileAttributes & 0x10) != 0) ||
          ((header.versionMadeBy >> 8) == 3 && (unixMode & 0xF000) == 0x4000);
      if (isDirectory) {
        if (header.uncompressedSize != 0) {
          throw quotaError(
            'Directory entry in $label archive declares non-zero '
            'uncompressed size: $rawName',
          );
        }
        continue;
      }

      fileCount += 1;
      if (maxFiles != null && fileCount > maxFiles) {
        throw quotaError(
          '$label archive exceeds maximum file count limit ($maxFiles).',
        );
      }

      if (header.uncompressedSize < 0 ||
          header.uncompressedSize >
              maxUncompressedBytes - totalUncompressedBytes) {
        throw quotaError(
          '$label archive exceeds cumulative uncompressed size quota of '
          '$maxUncompressedBytes bytes.',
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

/// Validates that adding [count] bytes will not underflow or exceed
/// [remainingBytes] minus [bytesWritten], throwing [onQuotaExceeded] otherwise.
int advanceArchiveByteQuota({
  required int bytesWritten,
  required int remainingBytes,
  required int count,
  required DomainError Function(String message) onQuotaExceeded,
  required String label,
}) {
  if (count < 0 || count > remainingBytes - bytesWritten) {
    throw onQuotaExceeded(
      '$label archive exceeds cumulative uncompressed size quota.',
    );
  }
  return bytesWritten + count;
}

/// Copies [stream] in bounded chunks, rejecting negative or oversized declared
/// lengths before allocating and stopping immediately when [availableBytes]
/// would be exceeded.
void copyBoundedArchiveStream(
  InputStream stream, {
  required int Function() availableBytes,
  required void Function(Uint8List chunk, int length) onChunk,
  required DomainError Function(String message) onQuotaExceeded,
  required String label,
}) {
  final expectedLength = stream.length;
  final initialAvailable = availableBytes();
  if (expectedLength < 0 || expectedLength > initialAvailable) {
    throw onQuotaExceeded(
      '$label archive exceeds cumulative uncompressed size quota.',
    );
  }
  if (expectedLength == 0 && stream.isEOS) {
    return;
  }
  final savedPosition = stream.position;
  try {
    final chunkSize = expectedLength > 0 && expectedLength < 65536
        ? expectedLength
        : 65536;
    final scratch = Uint8List(chunkSize);
    while (!stream.isEOS) {
      final available = availableBytes();
      final requestSize = available + 1 < scratch.length
          ? available + 1
          : scratch.length;
      final read = stream.readInto(scratch, 0, requestSize);
      if (read <= 0) {
        break;
      }
      onChunk(scratch, read);
    }
  } finally {
    stream.setPosition(savedPosition);
  }
}

/// In-memory [OutputStream] enforcing a strict byte ceiling during streaming
/// archive extraction.
final class BoundedMemoryOutputStream extends OutputStream {
  BoundedMemoryOutputStream({
    required this.remainingBytes,
    this.label = 'artifact',
    DomainError Function(String message)? onQuotaExceeded,
    super.byteOrder = ByteOrder.littleEndian,
  }) : _onQuotaExceeded = onQuotaExceeded ?? ValidationError.new;

  final int remainingBytes;
  final String label;
  final DomainError Function(String message) _onQuotaExceeded;
  Uint8List _buffer = Uint8List(0);
  int _length = 0;
  int bytesWritten = 0;

  void _record(int count) {
    bytesWritten = advanceArchiveByteQuota(
      bytesWritten: bytesWritten,
      remainingBytes: remainingBytes,
      count: count,
      onQuotaExceeded: _onQuotaExceeded,
      label: label,
    );
  }

  void _ensureCapacity(int requiredLength) {
    if (requiredLength <= _buffer.length) {
      return;
    }
    var nextCapacity = _buffer.isEmpty ? 64 : _buffer.length;
    if (nextCapacity > remainingBytes) {
      nextCapacity = remainingBytes;
    }
    while (nextCapacity < requiredLength) {
      if (nextCapacity >= remainingBytes ~/ 2) {
        nextCapacity = remainingBytes;
        break;
      }
      nextCapacity *= 2;
    }
    if (nextCapacity < requiredLength) {
      nextCapacity = requiredLength;
    }
    final grown = Uint8List(nextCapacity);
    if (_length > 0) {
      grown.setRange(0, _length, _buffer, 0);
    }
    _buffer = grown;
  }

  /// Returns and clears all buffered bytes.
  Uint8List takeBytes() {
    final result = _length == _buffer.length
        ? _buffer
        : _buffer.sublist(0, _length);
    _buffer = Uint8List(0);
    _length = 0;
    return result;
  }

  @override
  bool get isOpen => true;

  @override
  int get length => _length;

  @override
  void clear() {
    _buffer = Uint8List(0);
    _length = 0;
    bytesWritten = 0;
  }

  @override
  void flush() {}

  @override
  Future<void> close() async {}

  @override
  void closeSync() {}

  @override
  void writeByte(int value) {
    _record(1);
    _ensureCapacity(_length + 1);
    _buffer[_length++] = value;
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    final writeLength = length ?? bytes.length;
    if (writeLength < 0 || writeLength > bytes.length) {
      throw RangeError.range(writeLength, 0, bytes.length, 'length');
    }
    if (writeLength == 0) {
      return;
    }
    _record(writeLength);
    _ensureCapacity(_length + writeLength);
    _buffer.setRange(_length, _length + writeLength, bytes, 0);
    _length += writeLength;
  }

  @override
  void writeRange(Uint8List bytes, int start, int end) {
    if (start < 0 || end < start || end > bytes.length) {
      throw RangeError(
        'Invalid range [$start, $end) for length ${bytes.length}.',
      );
    }
    final writeLength = end - start;
    if (writeLength == 0) {
      return;
    }
    _record(writeLength);
    _ensureCapacity(_length + writeLength);
    _buffer.setRange(_length, _length + writeLength, bytes, start);
    _length += writeLength;
  }

  @override
  void writeStream(InputStream stream) {
    copyBoundedArchiveStream(
      stream,
      availableBytes: () => remainingBytes - bytesWritten,
      onChunk: (chunk, read) {
        _record(read);
        _ensureCapacity(_length + read);
        _buffer.setRange(_length, _length + read, chunk, 0);
        _length += read;
      },
      onQuotaExceeded: _onQuotaExceeded,
      label: label,
    );
  }

  @override
  void writeBackReference(int distance, int count) {
    if (count <= 0) {
      return;
    }
    _record(count);
    if (distance <= 0 || distance > _length) {
      throw ArchiveException('Invalid back-reference distance $distance.');
    }
    _ensureCapacity(_length + count);
    final start = _length - distance;
    final end = _length;
    var readIndex = start;
    for (var index = 0; index < count; index++) {
      _buffer[_length++] = _buffer[readIndex++];
      if (readIndex >= end) {
        readIndex = start;
      }
    }
  }

  @override
  Uint8List subset(int start, [int? end]) {
    final effectiveEnd = end ?? _length;
    if (start < 0 || effectiveEnd < start || effectiveEnd > _length) {
      throw RangeError(
        'Invalid subset range [$start, $effectiveEnd) for length $_length.',
      );
    }
    return _buffer.sublist(start, effectiveEnd);
  }
}

/// Validates and extracts all non-directory files from an in-memory ZIP archive
/// while enforcing entry-count and cumulative uncompressed byte quotas.
///
/// Always invokes [preflightZipCentralDirectory] before decoding entry bodies.
Map<String, Uint8List> extractZipEntriesBounded(
  Uint8List bytes, {
  required int maxEntries,
  required int maxUncompressedBytes,
  String label = 'artifact',
  DomainError Function(String message)? onQuotaExceeded,
}) {
  final quotaError = onQuotaExceeded ?? ValidationError.new;
  preflightZipCentralDirectory(
    bytes,
    maxEntries: maxEntries,
    maxUncompressedBytes: maxUncompressedBytes,
    label: label,
    onQuotaExceeded: quotaError,
  );

  final extracted = <String, Uint8List>{};
  final seenPaths = <String>{};
  var entryCount = 0;
  var totalBytes = 0;

  try {
    final inputStream = InputMemoryStream(bytes);
    final archive = ZipDecoder().decodeStream(inputStream, verify: true);
    for (final entry in archive.files) {
      if (entry.isSymbolicLink ||
          entry.isHardLink ||
          isUnixSymlinkMode(entry.mode)) {
        throw ForbiddenError(
          'Blocked link entry in $label archive: ${entry.name}',
        );
      }
      if (entry.mode != 0 && isUnsupportedUnixFileMode(entry.mode)) {
        throw ForbiddenError(
          'Blocked non-regular entry in $label archive: ${entry.name}',
        );
      }

      entryCount += 1;
      if (entryCount > maxEntries) {
        throw quotaError(
          '$label archive exceeds maximum entry count ($maxEntries).',
        );
      }

      final normalizedPath = validateStrictRelativePath(
        entry.name,
        allowTrailingSlash: true,
      );
      if (!seenPaths.add(normalizedPath.toLowerCase())) {
        throw ValidationError(
          'Duplicate entry path in $label archive: $normalizedPath',
        );
      }

      if (entry.isDirectory || entry.name.endsWith('/')) {
        continue;
      }

      final output = BoundedMemoryOutputStream(
        remainingBytes: maxUncompressedBytes - totalBytes,
        label: label,
        onQuotaExceeded: quotaError,
      );
      entry.writeContent(output);
      totalBytes += output.bytesWritten;
      extracted[normalizedPath] = output.takeBytes();
    }
  } on ArchiveException catch (error) {
    throw ValidationError('Invalid $label ZIP archive: ${error.message}');
  }
  return extracted;
}
