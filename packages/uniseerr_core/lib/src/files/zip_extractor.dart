import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as path;

import '../errors/domain_errors.dart';
import 'archive_preflight.dart';
import 'path_safety.dart';
import 'zip_preflight.dart';

/// Synchronously extracts a `.zip` or `.cbz` archive after strict central-
/// directory preflight and streaming uncompressed quota enforcement.
void extractZipArchiveSync({
  required String archivePath,
  required String targetDirectoryPath,
  required int maxFiles,
  required int maxUncompressedBytes,
}) {
  final targetDirectory = Directory(targetDirectoryPath);
  targetDirectory.createSync(recursive: true);

  final directoryPaths = <String>{targetDirectory.path};
  final filePaths = <String>[];

  final inputStream = InputFileStream(archivePath);
  try {
    // Reuse centralized ZIP central-directory preflight so encrypted entries,
    // non-regular POSIX modes, duplicate case-insensitive paths, unsafe paths,
    // symlinks, and quota bombs are rejected uniformly before decoding bodies.
    preflightZipCentralDirectoryStream(
      inputStream,
      maxEntries: maxFiles <= 1000000000 ? (maxFiles * 2 + 1024) : null,
      maxFiles: maxFiles,
      maxUncompressedBytes: maxUncompressedBytes,
      label: 'ZIP',
      onQuotaExceeded: (message) =>
          UpstreamError(message, code: 'archive_quota_exceeded'),
      normalizeEntryPath: validateArchiveEntryPath,
      allowBackslashDirectories: true,
    );

    inputStream.setPosition(0);
    final decoder = ZipDecoder();
    final archive = decoder.decodeStream(inputStream, verify: true);

    var fileCount = 0;
    var totalBytes = 0;

    for (final entry in archive.files) {
      if (entry.isSymbolicLink ||
          entry.isHardLink ||
          isUnixSymlinkMode(entry.mode)) {
        throw ForbiddenError('Blocked link entry in ZIP: ${entry.name}');
      }

      final safeRelativePath = validateArchiveEntryPath(entry.name);
      final destinationPath = resolvePathWithinRoot(
        targetDirectory,
        safeRelativePath,
      );

      final isDirectory =
          entry.isDirectory ||
          entry.name.endsWith('/') ||
          entry.name.endsWith(r'\');
      if (isDirectory) {
        final directory = Directory(destinationPath);
        _recordDirectoryHierarchy(directory, targetDirectory, directoryPaths);
        directory.createSync(recursive: true);
        continue;
      }

      fileCount += 1;
      if (fileCount > maxFiles) {
        throw UpstreamError(
          'Archive exceeds maximum file count limit ($maxFiles).',
          code: 'archive_quota_exceeded',
        );
      }
      if (entry.size > maxUncompressedBytes) {
        throw const UpstreamError(
          'Archive entry exceeds uncompressed size quota.',
          code: 'archive_quota_exceeded',
        );
      }

      final destinationFile = File(destinationPath);
      if (!destinationFile.parent.existsSync()) {
        _recordDirectoryHierarchy(
          destinationFile.parent,
          targetDirectory,
          directoryPaths,
        );
        destinationFile.parent.createSync(recursive: true);
      }

      final innerOutput = OutputFileStream(destinationFile.path);
      final quotaOutput = _QuotaCountingOutputStream(
        innerOutput,
        remainingBytes: maxUncompressedBytes - totalBytes,
      );
      try {
        entry.writeContent(quotaOutput);
        quotaOutput.closeSync();
        totalBytes += quotaOutput.bytesWritten;
        filePaths.add(destinationFile.path);
      } catch (_) {
        quotaOutput.closeSync();
        if (destinationFile.existsSync()) {
          try {
            destinationFile.deleteSync();
          } on FileSystemException {
            // Best-effort cleanup of partial file.
          }
        }
        rethrow;
      }
    }

    applyBatchContainerPermissions(
      directoryPaths.toList(growable: false),
      mode: containerDirectoryMode,
    );
    applyBatchContainerPermissions(filePaths, mode: containerFileMode);
  } on ArchiveException catch (error) {
    throw UpstreamError('Failed to decode ZIP archive: ${error.message}');
  } finally {
    inputStream.closeSync();
  }
}

void _recordDirectoryHierarchy(
  Directory directory,
  Directory root,
  Set<String> recorded,
) {
  final rootNormalized = path.normalize(root.absolute.path);
  var current = directory;
  while (true) {
    final normalized = path.normalize(current.absolute.path);
    if (!recorded.add(current.path) || normalized == rootNormalized) {
      break;
    }
    final parent = current.parent;
    if (parent.path == current.path) {
      break;
    }
    current = parent;
  }
}

final class _QuotaCountingOutputStream extends OutputStream {
  _QuotaCountingOutputStream(this._inner, {required this.remainingBytes})
    : super(byteOrder: _inner.byteOrder);

  final OutputFileStream _inner;
  final int remainingBytes;
  int bytesWritten = 0;

  static DomainError _quotaError(String _) => const UpstreamError(
    'Archive exceeds cumulative uncompressed size quota.',
    code: 'archive_quota_exceeded',
  );

  void _record(int count) {
    bytesWritten = advanceArchiveByteQuota(
      bytesWritten: bytesWritten,
      remainingBytes: remainingBytes,
      count: count,
      onQuotaExceeded: _quotaError,
      label: 'ZIP',
    );
  }

  @override
  bool get isOpen => _inner.isOpen;

  @override
  int get length => _inner.length;

  @override
  void clear() {
    bytesWritten = 0;
    _inner.clear();
  }

  @override
  void flush() {
    _inner.flush();
  }

  @override
  Future<void> close() => _inner.close();

  @override
  void closeSync() {
    _inner.closeSync();
  }

  @override
  void writeByte(int value) {
    _record(1);
    _inner.writeByte(value);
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
    _inner.writeBytes(bytes, length: writeLength);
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
    _inner.writeRange(bytes, start, end);
  }

  @override
  void writeStream(InputStream stream) {
    copyBoundedArchiveStream(
      stream,
      availableBytes: () => remainingBytes - bytesWritten,
      onChunk: (chunk, read) {
        _record(read);
        _inner.writeRange(chunk, 0, read);
      },
      onQuotaExceeded: _quotaError,
      label: 'ZIP',
    );
  }

  @override
  void writeBackReference(int distance, int count) {
    if (count <= 0) {
      return;
    }
    _record(count);
    _inner.writeBackReference(distance, count);
  }

  @override
  Uint8List subset(int start, [int? end]) => _inner.subset(start, end);
}
