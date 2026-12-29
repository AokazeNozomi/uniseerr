import 'dart:io';

import 'package:path/path.dart' as path;

import '../errors/domain_errors.dart';
import 'archive_preflight.dart';
import 'atomic_fs.dart';
import 'process_runner.dart';

const int _statBatchSize = 500;
const List<String> _compressedTarSuffixes = <String>[
  '.tar.gz',
  '.tgz',
  '.tar.bz2',
  '.tbz2',
  '.tar.xz',
  '.txz',
];

/// Returns `true` when [lowerName] ends with a compressed tar archive suffix.
bool isCompressedTarArchive(String lowerName) =>
    _compressedTarSuffixes.any(lowerName.endsWith);

/// Returns `true` when [lowerName] is a raw single-stream `.gz`, `.bz2`, or
/// `.xz` file (not a compressed tar archive).
bool isRawSingleStreamCompressed(String lowerName) {
  if (isCompressedTarArchive(lowerName)) {
    return false;
  }
  final extension = path.extension(lowerName);
  return extension == '.gz' || extension == '.bz2' || extension == '.xz';
}

bool _isTarArchive(String lowerName) =>
    lowerName.endsWith('.tar') || isCompressedTarArchive(lowerName);

bool _supportsStrictSymlinkSwitch(String sevenZipListOutput) {
  final match = RegExp(r'7-Zip(?:\s+\([^)]+\))?\s+(\d+)\.(\d+)')
      .firstMatch(sevenZipListOutput);
  if (match == null) {
    return false;
  }
  final major = int.tryParse(match.group(1)!) ?? 0;
  final minor = int.tryParse(match.group(2)!) ?? 0;
  return major > 25 || (major == 25 && minor >= 1);
}

/// Extracts an external archive (`.7z`, `.rar`, `.tar*`, etc.) using `bsdtar`
/// or `7zz`/`7z`, enforcing preflight metadata checks and post-extraction
/// symlink/hardlink/quota verification.
Future<void> extractExternalArchiveImpl(
  File archiveFile,
  Directory targetDirectory, {
  ArchiveQuotas quotas = const ArchiveQuotas(),
}) async {
  final lowerName = archiveFile.path.toLowerCase();
  if (isRawSingleStreamCompressed(lowerName)) {
    throw UnsupportedMediaTypeError(
      'Unsupported single-stream compressed format: ${path.basename(archiveFile.path)}',
    );
  }

  final isCompressedTar = isCompressedTarArchive(lowerName);
  final isTar = _isTarArchive(lowerName);
  final isRar = path.extension(lowerName) == '.rar';

  final bsdtar = await findExecutable(<String>['bsdtar']);
  if (isCompressedTar && bsdtar == null) {
    throw UpstreamError(
      'Cannot extract ${path.basename(archiveFile.path)}: bsdtar is required for compressed tar archives.',
    );
  }
  final sevenZip = isCompressedTar
      ? null
      : await findExecutable(<String>['7zz', '7z']);

  await targetDirectory.create(recursive: true);
  await applyContainerPermissionsAsync(targetDirectory.path, isDirectory: true);

  final List<String> extractCommand;
  if (bsdtar != null && (isTar || isRar || sevenZip == null)) {
    final listOutput = await runCommandWithTimeout(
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
    final listOutput = await runCommandWithTimeout(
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

  await runCommandWithTimeout(
    extractCommand.first,
    extractCommand.sublist(1),
    timeout: quotas.extractTimeout,
    operation: 'archive extraction',
  );

  final targetPath = targetDirectory.path;
  final maxFiles = quotas.maxFiles;
  final maxUncompressedBytes = quotas.maxUncompressedBytes;
  await runInKillableIsolate(
    () => verifyExtractedTreeSync(
      targetDirectoryPath: targetPath,
      maxFiles: maxFiles,
      maxUncompressedBytes: maxUncompressedBytes,
    ),
    timeout: quotas.extractTimeout,
    timeoutMessage: 'Extracted archive verification timed out.',
  );
}

/// Verifies an extracted directory tree synchronously, rejecting symlinks,
/// special files, hardlinks, root escapes, and quota violations.
void verifyExtractedTreeSync({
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

void _deleteEntityQuietly(FileSystemEntity entity) {
  try {
    entity.deleteSync();
  } on FileSystemException {
    // Best-effort cleanup.
  }
}
