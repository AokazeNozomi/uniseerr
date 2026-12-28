import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:archive/archive_io.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;

import '../errors/domain_errors.dart';
import 'archive_preflight.dart';
import 'path_safety.dart';
import 'zip_preflight.dart';

const int _unixFileTypeMask = 0xF000;
const int _unixSymlinkMode = 0xA000;
const int _maxCommandOutputBytes = 16 * 1024 * 1024;
const int _statBatchSize = 500;

const Set<String> _zipExtensions = <String>{'.zip', '.cbz'};
const List<String> _compressedTarSuffixes = <String>[
  '.tar.gz',
  '.tgz',
  '.tar.bz2',
  '.tbz2',
  '.tar.xz',
  '.txz',
];
const Set<String> _externalExtensions = <String>{
  '.7z',
  '.rar',
  '.tar',
  '.tgz',
  '.txz',
  '.tbz2',
  '.exe',
  '.001',
};

/// Hardened archive extractor enforcing path validation, symlink/hardlink
/// blocking, strict metadata preflight, and uncompressed byte/file quotas.
class ArchiveExtractor {
  const ArchiveExtractor();

  /// Validates an archive entry path before extraction.
  static String validateEntryPath(String rawPath) =>
      validateArchiveEntryPath(rawPath);

  /// Dispatches archive extraction by file extension.
  ///
  /// Rejects raw single-stream `.gz`, `.bz2`, and `.xz` files because they are
  /// not extracted through a byte-capped stream and cannot be trusted for
  /// preflight size headers.
  Future<void> extract(
    File archiveFile,
    Directory targetDirectory, {
    ArchiveQuotas quotas = const ArchiveQuotas(),
  }) async {
    final lowerName = archiveFile.path.toLowerCase();
    final extension = path.extension(lowerName);
    if (_zipExtensions.contains(extension)) {
      await extractZipArchive(archiveFile, targetDirectory, quotas: quotas);
      return;
    }
    if (_isRawSingleStreamCompressed(lowerName)) {
      throw UnsupportedMediaTypeError(
        'Unsupported single-stream compressed format: ${path.basename(archiveFile.path)}',
      );
    }
    if (_externalExtensions.contains(extension) ||
        _isCompressedTarArchive(lowerName)) {
      await extractExternalArchive(
        archiveFile,
        targetDirectory,
        quotas: quotas,
      );
      return;
    }
    throw UnsupportedMediaTypeError(
      'Unsupported archive format: ${path.basename(archiveFile.path)}',
    );
  }

  static final Map<String, Future<String?>> _executableCache =
      <String, Future<String?>>{};

  /// Extracts a `.zip` or `.cbz` archive in a killable worker isolate using
  /// `package:archive` while rejecting encrypted entries, symlinks,
  /// non-regular POSIX modes, duplicate case-insensitive paths, path traversal,
  /// and uncompressed size/file bombs.
  Future<void> extractZipArchive(
    File archiveFile,
    Directory targetDirectory, {
    ArchiveQuotas quotas = const ArchiveQuotas(),
  }) async {
    final archivePath = archiveFile.path;
    final targetPath = targetDirectory.path;
    final maxFiles = quotas.maxFiles;
    final maxUncompressedBytes = quotas.maxUncompressedBytes;

    await _runInKillableIsolate(
      () => _extractZipArchiveSync(
        archivePath: archivePath,
        targetDirectoryPath: targetPath,
        maxFiles: maxFiles,
        maxUncompressedBytes: maxUncompressedBytes,
      ),
      timeout: quotas.extractTimeout,
      timeoutMessage: 'ZIP archive extraction timed out.',
    );
  }

  /// Extracts an external archive (`.7z`, `.rar`, `.tar*`, etc.).
  ///
  /// Prefers `bsdtar` for all tar formats and `.rar`; for compressed tarballs
  /// (`.tar.gz`, `.tgz`, `.tar.bz2`, `.tbz2`, `.tar.xz`, `.txz`), fails closed
  /// unless `bsdtar` is installed (never falling back to `7zz`, which only
  /// inspects the outer compression stream). For other formats (`.7z`, plain
  /// `.tar`, etc.), uses `7zz`/`7z` or falls back to `bsdtar`. Rejects raw
  /// single-stream `.gz`/`.bz2`/`.xz` files.
  Future<void> extractExternalArchive(
    File archiveFile,
    Directory targetDirectory, {
    ArchiveQuotas quotas = const ArchiveQuotas(),
  }) async {
    final lowerName = archiveFile.path.toLowerCase();
    if (_isRawSingleStreamCompressed(lowerName)) {
      throw UnsupportedMediaTypeError(
        'Unsupported single-stream compressed format: ${path.basename(archiveFile.path)}',
      );
    }

    final isCompressedTar = _isCompressedTarArchive(lowerName);
    final isTar = _isTarArchive(lowerName);
    final isRar = path.extension(lowerName) == '.rar';

    final bsdtar = await _findExecutable(<String>['bsdtar']);
    if (isCompressedTar && bsdtar == null) {
      throw UpstreamError(
        'Cannot extract ${path.basename(archiveFile.path)}: bsdtar is required for compressed tar archives.',
      );
    }
    final sevenZip = isCompressedTar
        ? null
        : await _findExecutable(<String>['7zz', '7z']);

    await targetDirectory.create(recursive: true);
    await applyContainerPermissionsAsync(
      targetDirectory.path,
      isDirectory: true,
    );

    final List<String> extractCommand;
    if (bsdtar != null && (isTar || isRar || sevenZip == null)) {
      final listOutput = await _runCommandWithTimeout(
        bsdtar,
        <String>['-tvf', archiveFile.path],
        timeout: quotas.listTimeout,
        operation: 'archive inspection',
      );
      parseBsdtarVerboseListing(listOutput, quotas: quotas);
      extractCommand = <String>[
        bsdtar,
        '-xf',
        archiveFile.path,
        '-C',
        targetDirectory.path,
        '--no-same-owner',
        '--no-same-permissions',
      ];
    } else if (sevenZip != null) {
      final listOutput = await _runCommandWithTimeout(
        sevenZip,
        <String>['l', '-slt', '-p-', '--', archiveFile.path],
        timeout: quotas.listTimeout,
        operation: 'archive inspection',
      );
      parseSevenZipSltListing(listOutput, quotas: quotas);
      extractCommand = <String>[
        sevenZip,
        'x',
        '-y',
        '-p-',
        if (_supportsStrictSymlinkSwitch(listOutput)) '-snld0',
        '-o${targetDirectory.path}',
        '--',
        archiveFile.path,
      ];
    } else {
      throw UpstreamError(
        'Cannot extract ${path.basename(archiveFile.path)}: neither 7zz/7z nor bsdtar is available.',
      );
    }

    await _runCommandWithTimeout(
      extractCommand.first,
      extractCommand.sublist(1),
      timeout: quotas.extractTimeout,
      operation: 'archive extraction',
    );

    final targetPath = targetDirectory.path;
    final maxFiles = quotas.maxFiles;
    final maxUncompressedBytes = quotas.maxUncompressedBytes;
    await _runInKillableIsolate(
      () => _verifyExtractedTreeSync(
        targetDirectoryPath: targetPath,
        maxFiles: maxFiles,
        maxUncompressedBytes: maxUncompressedBytes,
      ),
      timeout: quotas.extractTimeout,
      timeoutMessage: 'Extracted archive verification timed out.',
    );
  }

  /// Verifies an already-extracted directory tree inside a killable worker
  /// isolate.
  @visibleForTesting
  static Future<void> verifyExtractedTreeForTesting(
    Directory targetDirectory, {
    ArchiveQuotas quotas = const ArchiveQuotas(),
  }) {
    final targetPath = targetDirectory.path;
    final maxFiles = quotas.maxFiles;
    final maxUncompressedBytes = quotas.maxUncompressedBytes;
    return _runInKillableIsolate(
      () => _verifyExtractedTreeSync(
        targetDirectoryPath: targetPath,
        maxFiles: maxFiles,
        maxUncompressedBytes: maxUncompressedBytes,
      ),
      timeout: quotas.extractTimeout,
      timeoutMessage: 'Extracted archive verification timed out.',
    );
  }

  /// Runs a subprocess with malformed-tolerant UTF-8 decoding, bounded output
  /// capture, stream error handling, and timeout termination.
  @visibleForTesting
  static Future<String> runCommandWithTimeoutForTesting(
    String executable,
    List<String> arguments, {
    required Duration timeout,
    required String operation,
    int maxOutputBytes = _maxCommandOutputBytes,
  }) => _runCommandWithTimeout(
    executable,
    arguments,
    timeout: timeout,
    operation: operation,
    maxOutputBytes: maxOutputBytes,
  );

  static bool _supportsStrictSymlinkSwitch(String sevenZipListOutput) {
    final match = RegExp(r'7-Zip(?:\s+\([^)]+\))?\s+(\d+)\.(\d+)')
        .firstMatch(sevenZipListOutput);
    if (match == null) {
      return false;
    }
    final major = int.tryParse(match.group(1)!) ?? 0;
    final minor = int.tryParse(match.group(2)!) ?? 0;
    return major > 25 || (major == 25 && minor >= 1);
  }

  static bool _isCompressedTarArchive(String lowerName) =>
      _compressedTarSuffixes.any(lowerName.endsWith);

  static bool _isTarArchive(String lowerName) =>
      lowerName.endsWith('.tar') || _isCompressedTarArchive(lowerName);

  static bool _isRawSingleStreamCompressed(String lowerName) {
    if (_isCompressedTarArchive(lowerName)) {
      return false;
    }
    final extension = path.extension(lowerName);
    return extension == '.gz' || extension == '.bz2' || extension == '.xz';
  }

  static Future<String?> _findExecutable(List<String> candidates) async {
    for (final candidate in candidates) {
      final resolved = await _resolveExecutable(candidate);
      if (resolved != null) {
        return resolved;
      }
    }
    return null;
  }

  static Future<String?> _resolveExecutable(String candidate) {
    final cached = _executableCache[candidate];
    if (cached != null) {
      return cached;
    }
    final lookupCommand = Platform.isWindows ? 'where' : 'which';
    final future = () async {
      try {
        final result = await Process.run(lookupCommand, <String>[candidate]);
        if (result.exitCode == 0) {
          final firstLine = (result.stdout as String)
              .split(RegExp(r'\r?\n'))
              .map((line) => line.trim())
              .firstWhere((line) => line.isNotEmpty, orElse: () => '');
          if (firstLine.isNotEmpty) {
            return firstLine;
          }
        }
      } on ProcessException {
        return null;
      }
      return null;
    }();
    _executableCache[candidate] = future;
    return future;
  }

  static Future<String> _runCommandWithTimeout(
    String executable,
    List<String> arguments, {
    required Duration timeout,
    required String operation,
    int maxOutputBytes = _maxCommandOutputBytes,
  }) async {
    final process = await Process.start(executable, arguments);
    // Close stdin immediately so tools like bsdtar/7zz cannot block waiting
    // for interactive password prompts on encrypted archives.
    unawaited(process.stdin.close().catchError((Object _) {}));
    final stdoutBytes = BytesBuilder(copy: false);
    final stderrBytes = BytesBuilder(copy: false);
    final stdoutDone = Completer<void>();
    final stderrDone = Completer<void>();

    var stdoutLength = 0;
    var stderrLength = 0;
    UpstreamError? overflowError;
    Object? streamError;

    late final StreamSubscription<List<int>> stdoutSubscription;
    late final StreamSubscription<List<int>> stderrSubscription;

    void handleOverflow(String streamName, Completer<void> doneCompleter) {
      overflowError ??= UpstreamError(
        'Command $streamName exceeded $maxOutputBytes bytes during $operation.',
      );
      process.kill(ProcessSignal.sigkill);
      if (!doneCompleter.isCompleted) {
        doneCompleter.complete();
      }
    }

    stdoutSubscription = process.stdout.listen(
      (chunk) {
        if (stdoutDone.isCompleted) {
          return;
        }
        stdoutLength += chunk.length;
        if (stdoutLength > maxOutputBytes) {
          handleOverflow('stdout', stdoutDone);
          unawaited(stdoutSubscription.cancel());
          return;
        }
        stdoutBytes.add(chunk);
      },
      onError: (Object error) {
        streamError ??= error;
        if (!stdoutDone.isCompleted) {
          stdoutDone.complete();
        }
      },
      onDone: () {
        if (!stdoutDone.isCompleted) {
          stdoutDone.complete();
        }
      },
      cancelOnError: true,
    );

    stderrSubscription = process.stderr.listen(
      (chunk) {
        if (stderrDone.isCompleted) {
          return;
        }
        stderrLength += chunk.length;
        if (stderrLength > maxOutputBytes) {
          handleOverflow('stderr', stderrDone);
          unawaited(stderrSubscription.cancel());
          return;
        }
        stderrBytes.add(chunk);
      },
      onError: (Object error) {
        streamError ??= error;
        if (!stderrDone.isCompleted) {
          stderrDone.complete();
        }
      },
      onDone: () {
        if (!stderrDone.isCompleted) {
          stderrDone.complete();
        }
      },
      cancelOnError: true,
    );

    final deadline = DateTime.now().add(timeout);
    try {
      final exitCode = await process.exitCode.timeout(
        timeout,
        onTimeout: () {
          process.kill(ProcessSignal.sigkill);
          throw UpstreamError('Timed out during $operation.');
        },
      );
      if (overflowError != null) {
        throw overflowError!;
      }
      if (!stdoutDone.isCompleted || !stderrDone.isCompleted) {
        final drainRemaining = deadline.difference(DateTime.now());
        if (drainRemaining <= Duration.zero) {
          process.kill(ProcessSignal.sigkill);
          throw UpstreamError('Timed out draining output during $operation.');
        }
        await Future.wait(<Future<void>>[
          stdoutDone.future,
          stderrDone.future,
        ]).timeout(
          drainRemaining,
          onTimeout: () {
            process.kill(ProcessSignal.sigkill);
            throw UpstreamError('Timed out draining output during $operation.');
          },
        );
      }
      if (overflowError != null) {
        throw overflowError!;
      }
      if (streamError != null) {
        throw UpstreamError(
          'Failed reading output during $operation: $streamError',
        );
      }
      const decoder = Utf8Decoder(allowMalformed: true);
      if (exitCode != 0) {
        final details = decoder.convert(stderrBytes.takeBytes()).trim();
        throw UpstreamError(
          details.isEmpty
              ? 'Failed during $operation (exit code $exitCode).'
              : 'Failed during $operation: $details',
        );
      }
      return decoder.convert(stdoutBytes.takeBytes());
    } catch (_) {
      process.kill(ProcessSignal.sigkill);
      rethrow;
    } finally {
      await Future.wait(<Future<void>>[
        stdoutSubscription.cancel(),
        stderrSubscription.cancel(),
      ]);
    }
  }
}

void _extractZipArchiveSync({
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
      normalizeEntryPath: ArchiveExtractor.validateEntryPath,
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
          (entry.mode & _unixFileTypeMask) == _unixSymlinkMode) {
        throw ForbiddenError('Blocked link entry in ZIP: ${entry.name}');
      }

      final safeRelativePath = ArchiveExtractor.validateEntryPath(entry.name);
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

void _verifyExtractedTreeSync({
  required String targetDirectoryPath,
  required int maxFiles,
  required int maxUncompressedBytes,
}) {
  final targetDirectory = Directory(targetDirectoryPath);
  final canonicalRoot = path.normalize(
    targetDirectory.resolveSymbolicLinksSync(),
  );
  final separator = path.separator;
  final rootPrefix = canonicalRoot.endsWith(separator)
      ? canonicalRoot
      : '$canonicalRoot$separator';

  final directoryPaths = <String>[targetDirectory.path];
  final filePaths = <String>[];
  var fileCount = 0;
  var totalBytes = 0;

  for (final entity in targetDirectory.listSync(
    recursive: true,
    followLinks: false,
  )) {
    final entityType = FileSystemEntity.typeSync(
      entity.path,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.link) {
      _deleteEntityQuietly(entity);
      throw ForbiddenError(
        'Blocked extracted symlink: ${path.basename(entity.path)}',
      );
    }
    if (entityType != FileSystemEntityType.directory &&
        entityType != FileSystemEntityType.file) {
      _deleteEntityQuietly(entity);
      throw ForbiddenError(
        'Blocked non-regular extracted entry: ${path.basename(entity.path)}',
      );
    }

    final resolved = path.normalize(entity.resolveSymbolicLinksSync());
    final comparableRoot = Platform.isWindows
        ? canonicalRoot.toLowerCase()
        : canonicalRoot;
    final comparablePrefix = Platform.isWindows
        ? rootPrefix.toLowerCase()
        : rootPrefix;
    final comparableResolved = Platform.isWindows
        ? resolved.toLowerCase()
        : resolved;
    if (comparableResolved != comparableRoot &&
        !comparableResolved.startsWith(comparablePrefix)) {
      throw ForbiddenError(
        'Extracted entry escapes target directory: ${path.basename(entity.path)}',
      );
    }

    if (entityType == FileSystemEntityType.directory) {
      directoryPaths.add(entity.path);
    } else {
      fileCount += 1;
      if (fileCount > maxFiles) {
        throw UpstreamError(
          'Extracted archive exceeds maximum file count limit ($maxFiles).',
          code: 'archive_quota_exceeded',
        );
      }
      final fileSize = File(entity.path).lengthSync();
      totalBytes += fileSize;
      if (totalBytes > maxUncompressedBytes) {
        throw const UpstreamError(
          'Extracted archive exceeds cumulative uncompressed size quota.',
          code: 'archive_quota_exceeded',
        );
      }
      filePaths.add(entity.path);
    }
  }

  if (!Platform.isWindows) {
    _rejectHardlinksInBatches(filePaths);
  }
  applyBatchContainerPermissions(directoryPaths, mode: containerDirectoryMode);
  applyBatchContainerPermissions(filePaths, mode: containerFileMode);
}

void _rejectHardlinksInBatches(List<String> filePaths) {
  for (var start = 0; start < filePaths.length; start += _statBatchSize) {
    final end = start + _statBatchSize < filePaths.length
        ? start + _statBatchSize
        : filePaths.length;
    final chunk = filePaths.sublist(start, end);
    final arguments = Platform.isMacOS
        ? <String>['-f', '%l', '--', ...chunk]
        : <String>['-c', '%h', '--', ...chunk];
    var batchSucceeded = false;
    try {
      final result = Process.runSync('stat', arguments);
      if (result.exitCode == 0) {
        final lines = (result.stdout as String)
            .split(RegExp(r'\r?\n'))
            .where((line) => line.trim().isNotEmpty)
            .toList(growable: false);
        if (lines.length == chunk.length) {
          batchSucceeded = true;
          for (var index = 0; index < chunk.length; index++) {
            final linkCount = int.tryParse(lines[index].trim());
            if (linkCount == null) {
              throw ForbiddenError(
                'Unable to verify link count for extracted entry: ${path.basename(chunk[index])}',
              );
            }
            if (linkCount > 1) {
              _deleteEntityQuietly(File(chunk[index]));
              throw ForbiddenError(
                'Blocked extracted hardlink: ${path.basename(chunk[index])}',
              );
            }
          }
        }
      }
    } on ProcessException {
      // Fall back to per-file stat below.
    }

    if (!batchSucceeded) {
      for (final filePath in chunk) {
        final linkCount = _readPosixLinkCount(filePath);
        if (linkCount == null) {
          throw ForbiddenError(
            'Unable to verify link count for extracted entry: ${path.basename(filePath)}',
          );
        }
        if (linkCount > 1) {
          _deleteEntityQuietly(File(filePath));
          throw ForbiddenError(
            'Blocked extracted hardlink: ${path.basename(filePath)}',
          );
        }
      }
    }
  }
}

int? _readPosixLinkCount(String filePath) {
  final arguments = Platform.isMacOS
      ? <String>['-f', '%l', '--', filePath]
      : <String>['-c', '%h', '--', filePath];
  try {
    final result = Process.runSync('stat', arguments);
    if (result.exitCode != 0) {
      return null;
    }
    return int.tryParse((result.stdout as String).trim());
  } on ProcessException {
    return null;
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

void _deleteEntityQuietly(FileSystemEntity entity) {
  try {
    entity.deleteSync();
  } on FileSystemException {
    // Best-effort cleanup.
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

Future<void> _runInKillableIsolate(
  void Function() action, {
  required Duration timeout,
  required String timeoutMessage,
}) async {
  final resultPort = ReceivePort();
  final completer = Completer<void>();
  Isolate? spawned;
  Timer? timer;

  void finishError(Object error) {
    if (!completer.isCompleted) {
      completer.completeError(error);
    }
  }

  resultPort.listen((Object? message) {
    if (message == null) {
      finishError(
        const UpstreamError('Archive worker isolate exited unexpectedly.'),
      );
      return;
    }
    if (message is List && message.isNotEmpty) {
      final tag = message.first;
      if (tag == 'ok') {
        if (!completer.isCompleted) {
          completer.complete();
        }
        return;
      }
      if (tag == 'err' && message.length >= 2) {
        finishError(
          message[1] as Object? ??
              const UpstreamError('Archive worker isolate failed.'),
        );
        return;
      }
      if (tag is String) {
        finishError(UpstreamError(tag));
        return;
      }
    }
    finishError(
      const UpstreamError('Unexpected message from archive worker isolate.'),
    );
  });

  try {
    spawned = await Isolate.spawn<(SendPort, void Function())>(
      _isolateWorkerEntrypoint,
      (resultPort.sendPort, action),
      onExit: resultPort.sendPort,
      onError: resultPort.sendPort,
      errorsAreFatal: true,
    );
    timer = Timer(timeout, () {
      spawned?.kill(priority: Isolate.immediate);
      finishError(UpstreamError(timeoutMessage));
    });
    await completer.future;
  } finally {
    timer?.cancel();
    spawned?.kill(priority: Isolate.immediate);
    resultPort.close();
  }
}

void _isolateWorkerEntrypoint((SendPort, void Function()) payload) {
  final (sendPort, action) = payload;
  try {
    action();
    sendPort.send(const <Object?>['ok']);
  } on Object catch (error) {
    try {
      sendPort.send(<Object?>['err', error]);
    } on ArgumentError {
      sendPort.send(<Object?>['err', UpstreamError(error.toString())]);
    }
  }
}
