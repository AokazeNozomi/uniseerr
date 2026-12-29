import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as path;

import '../errors/domain_errors.dart';

/// Default POSIX permission mode for promoted media directories (`0775`).
const int containerDirectoryMode = 0x1FD; // 0o775

/// Default POSIX permission mode for promoted media files (`0664`).
const int containerFileMode = 0x1B4; // 0o664

/// Restrictive POSIX permission mode for secret-bearing files (`0600`).
const int privateFileMode = 0x180; // 0o600

const int _chmodBatchSize = 500;
const ForbiddenError _uniformForbiddenPathError = ForbiddenError(
  'Access to path is forbidden.',
);
final Random _secureRandom = Random.secure();

/// Applies container-compatible POSIX permissions using `chmod`.
///
/// Defaults to `0775` for directories and `0664` for files. Throws
/// [FileSystemException] on non-zero `chmod` exit or invocation failure when
/// [failOnError] is `true` or [mode] is [privateFileMode] (`0600`). No-op on
/// Windows.
void applyContainerPermissions(
  String targetPath, {
  bool isDirectory = false,
  int? mode,
  bool failOnError = false,
}) {
  final effectiveMode =
      mode ?? (isDirectory ? containerDirectoryMode : containerFileMode);
  applyBatchContainerPermissions(
    <String>[targetPath],
    mode: effectiveMode,
    failOnError: failOnError,
  );
}

/// Applies [mode] to [targetPaths] in bounded `chmod` batches on POSIX.
///
/// Throws [FileSystemException] on failure when [failOnError] is `true` or
/// [mode] is [privateFileMode] (`0600`). No-op on Windows.
void applyBatchContainerPermissions(
  List<String> targetPaths, {
  required int mode,
  bool failOnError = false,
}) {
  if (Platform.isWindows || targetPaths.isEmpty) {
    return;
  }
  final mustFailOnError = failOnError || mode == privateFileMode;
  final octalMode = _formatOctalMode(mode);
  for (final chunk in _chunkPaths(targetPaths)) {
    try {
      final result = Process.runSync('chmod', _chmodArgs(octalMode, chunk));
      _checkChmodResult(result, octalMode, chunk, mustFailOnError);
    } on ProcessException catch (error) {
      if (mustFailOnError) {
        throw _chmodInvocationException(octalMode, chunk, error);
      }
    }
  }
}

/// Applies container-compatible POSIX permissions asynchronously using `chmod`.
///
/// Defaults to `0775` for directories and `0664` for files. Throws
/// [FileSystemException] on non-zero `chmod` exit or invocation failure when
/// [failOnError] is `true` or [mode] is [privateFileMode] (`0600`). No-op on
/// Windows.
Future<void> applyContainerPermissionsAsync(
  String targetPath, {
  bool isDirectory = false,
  int? mode,
  bool failOnError = false,
}) {
  final effectiveMode =
      mode ?? (isDirectory ? containerDirectoryMode : containerFileMode);
  return applyBatchContainerPermissionsAsync(
    <String>[targetPath],
    mode: effectiveMode,
    failOnError: failOnError,
  );
}

/// Applies [mode] to [targetPaths] asynchronously in bounded `chmod` batches
/// on POSIX.
///
/// Throws [FileSystemException] on failure when [failOnError] is `true` or
/// [mode] is [privateFileMode] (`0600`). No-op on Windows.
Future<void> applyBatchContainerPermissionsAsync(
  List<String> targetPaths, {
  required int mode,
  bool failOnError = false,
}) async {
  if (Platform.isWindows || targetPaths.isEmpty) {
    return;
  }
  final mustFailOnError = failOnError || mode == privateFileMode;
  final octalMode = _formatOctalMode(mode);
  for (final chunk in _chunkPaths(targetPaths)) {
    try {
      final result = await Process.run('chmod', _chmodArgs(octalMode, chunk));
      _checkChmodResult(result, octalMode, chunk, mustFailOnError);
    } on ProcessException catch (error) {
      if (mustFailOnError) {
        throw _chmodInvocationException(octalMode, chunk, error);
      }
    }
  }
}

/// Writes [bytes] atomically to [destination] via an exclusively created
/// sibling temporary file.
///
/// Rejects symlinks at [destination] and `destination.parent`. When [posixMode]
/// is [privateFileMode] (`0600`), restricts the empty temporary file to `0600`
/// (failing closed on `chmod` error) before writing any bytes and does not
/// widen `destination.parent` to `0775`.
Future<File> atomicWriteFile(
  File destination,
  List<int> bytes, {
  int posixMode = containerFileMode,
}) async {
  final parent = destination.parent;
  if (await FileSystemEntity.type(parent.path, followLinks: false) ==
          FileSystemEntityType.link ||
      await FileSystemEntity.type(destination.path, followLinks: false) ==
          FileSystemEntityType.link) {
    throw _uniformForbiddenPathError;
  }

  final isPrivate = posixMode == privateFileMode;
  await parent.create(recursive: true);
  if (!isPrivate) {
    await applyContainerPermissionsAsync(parent.path, isDirectory: true);
  }

  final temporaryName =
      '.${path.basename(destination.path)}.${_randomToken()}.tmp';
  final temporaryFile = File(path.join(parent.path, temporaryName));
  var temporaryCreated = false;
  try {
    await temporaryFile.create(exclusive: true);
    temporaryCreated = true;
    if (isPrivate) {
      await applyContainerPermissionsAsync(
        temporaryFile.path,
        mode: privateFileMode,
        failOnError: true,
      );
    }

    final sink = await temporaryFile.open(mode: FileMode.writeOnly);
    try {
      await sink.writeFrom(bytes);
      await sink.flush();
    } finally {
      await sink.close();
    }

    if (!isPrivate) {
      await applyContainerPermissionsAsync(temporaryFile.path, mode: posixMode);
    }
    final promoted = await temporaryFile.rename(destination.path);
    await applyContainerPermissionsAsync(
      promoted.path,
      mode: posixMode,
      failOnError: isPrivate,
    );
    return promoted;
  } catch (_) {
    if (temporaryCreated && await temporaryFile.exists()) {
      try {
        await temporaryFile.delete();
      } on FileSystemException {
        // Best-effort cleanup of staging file.
      }
    }
    rethrow;
  }
}

/// Atomically promotes [stagedDirectory] into [finalDirectory] with `0775`
/// directories and `0664` files on POSIX.
///
/// If [finalDirectory] already exists, swaps it aside to a sibling backup
/// directory first and rolls back cleanly if moving the replacement fails.
Future<Directory> atomicPromoteDirectory(
  Directory stagedDirectory,
  Directory finalDirectory,
) async {
  await _rejectSymlinksInTree(stagedDirectory);
  final parent = finalDirectory.parent;
  await parent.create(recursive: true);
  await applyContainerPermissionsAsync(parent.path, isDirectory: true);
  await _applyTreePermissions(stagedDirectory);

  final token = _randomToken();
  final baseName = path.basename(finalDirectory.path);
  var replacementDirectory = stagedDirectory;
  var copiedAcrossDevices = false;

  if (!await finalDirectory.exists()) {
    try {
      final promoted = await stagedDirectory.rename(finalDirectory.path);
      await applyContainerPermissionsAsync(promoted.path, isDirectory: true);
      return promoted;
    } on FileSystemException catch (error) {
      if (!_isCrossDeviceError(error)) {
        rethrow;
      }
    }

    final sibling = Directory(path.join(parent.path, '.$baseName.new.$token'));
    try {
      await _copyDirectoryRecursive(stagedDirectory, sibling);
      await _applyTreePermissions(sibling);
      final promoted = await sibling.rename(finalDirectory.path);
      await applyContainerPermissionsAsync(promoted.path, isDirectory: true);
      await deleteDirectoryBestEffort(stagedDirectory);
      return promoted;
    } catch (_) {
      await deleteDirectoryBestEffort(sibling);
      rethrow;
    }
  }

  final backupDirectory = Directory(
    path.join(parent.path, '.$baseName.bak.$token'),
  );
  final candidateSibling = Directory(
    path.join(parent.path, '.$baseName.new.$token'),
  );

  try {
    try {
      replacementDirectory = await stagedDirectory.rename(
        candidateSibling.path,
      );
    } on FileSystemException catch (error) {
      if (!_isCrossDeviceError(error)) {
        rethrow;
      }
      copiedAcrossDevices = true;
      replacementDirectory = candidateSibling;
      await _copyDirectoryRecursive(stagedDirectory, candidateSibling);
    }

    await _applyTreePermissions(replacementDirectory);
    await finalDirectory.rename(backupDirectory.path);
    try {
      await replacementDirectory.rename(finalDirectory.path);
    } catch (_) {
      await backupDirectory.rename(finalDirectory.path);
      rethrow;
    }
  } catch (_) {
    if (replacementDirectory.path != stagedDirectory.path &&
        await replacementDirectory.exists()) {
      if (copiedAcrossDevices) {
        await deleteDirectoryBestEffort(replacementDirectory);
      } else {
        try {
          await replacementDirectory.rename(stagedDirectory.path);
        } on FileSystemException {
          // Preserve replacementDirectory so staged data is never lost.
        }
      }
    }
    rethrow;
  }

  await deleteDirectoryBestEffort(backupDirectory);
  if (copiedAcrossDevices) {
    await deleteDirectoryBestEffort(stagedDirectory);
  }
  return finalDirectory;
}

/// Recursively deletes [directory] if present, suppressing [FileSystemException].
Future<void> deleteDirectoryBestEffort(Directory directory) async {
  try {
    if (await directory.exists()) {
      await directory.delete(recursive: true);
    }
  } on FileSystemException {
    // Best-effort cleanup.
  }
}

/// Reads up to [maxBytes] from [file] incrementally, returning `null` and
/// stopping immediately if the file exceeds [maxBytes].
Future<Uint8List?> readFileBytesBounded(
  File file, {
  required int maxBytes,
}) async {
  if (maxBytes <= 0) {
    throw ArgumentError.value(maxBytes, 'maxBytes', 'Must be > 0.');
  }
  final builder = BytesBuilder(copy: false);
  await for (final chunk in file.openRead()) {
    if (builder.length + chunk.length > maxBytes) {
      return null;
    }
    builder.add(chunk);
  }
  return builder.takeBytes();
}

String _formatOctalMode(int mode) => mode.toRadixString(8).padLeft(4, '0');

Iterable<List<String>> _chunkPaths(List<String> targetPaths) sync* {
  for (var start = 0; start < targetPaths.length; start += _chmodBatchSize) {
    final end = start + _chmodBatchSize < targetPaths.length
        ? start + _chmodBatchSize
        : targetPaths.length;
    yield targetPaths.sublist(start, end);
  }
}

List<String> _chmodArgs(String octalMode, List<String> chunk) => <String>[
  octalMode,
  '--',
  ...chunk,
];

void _checkChmodResult(
  ProcessResult result,
  String octalMode,
  List<String> chunk,
  bool mustFailOnError,
) {
  if (result.exitCode != 0 && mustFailOnError) {
    final details = '${result.stderr}'.trim();
    throw FileSystemException(
      details.isEmpty
          ? 'chmod $octalMode failed with exit code ${result.exitCode}.'
          : 'chmod $octalMode failed: $details',
      chunk.length == 1 ? chunk.first : null,
    );
  }
}

FileSystemException _chmodInvocationException(
  String octalMode,
  List<String> chunk,
  ProcessException error,
) => FileSystemException(
  'Failed to execute chmod $octalMode: ${error.message}',
  chunk.length == 1 ? chunk.first : null,
);

Future<void> _rejectSymlinksInTree(Directory root) async {
  if (await FileSystemEntity.type(root.path, followLinks: false) ==
      FileSystemEntityType.link) {
    throw const ForbiddenError('Refusing to promote symlink.');
  }
  if (!await root.exists()) {
    return;
  }
  await for (final entity in root.list(recursive: true, followLinks: false)) {
    final entityType = await FileSystemEntity.type(
      entity.path,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.link) {
      throw const ForbiddenError('Refusing to promote symlink.');
    }
  }
}

Future<void> _applyTreePermissions(Directory root) async {
  if (Platform.isWindows || !await root.exists()) {
    return;
  }
  final directoryPaths = <String>[root.path];
  final filePaths = <String>[];
  await for (final entity in root.list(recursive: true, followLinks: false)) {
    final entityType = await FileSystemEntity.type(
      entity.path,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.directory) {
      directoryPaths.add(entity.path);
    } else if (entityType == FileSystemEntityType.file) {
      filePaths.add(entity.path);
    }
  }
  await applyBatchContainerPermissionsAsync(
    directoryPaths,
    mode: containerDirectoryMode,
  );
  await applyBatchContainerPermissionsAsync(filePaths, mode: containerFileMode);
}

Future<void> _copyDirectoryRecursive(
  Directory source,
  Directory destination,
) async {
  await destination.create(recursive: true);
  await for (final entity in source.list(
    recursive: false,
    followLinks: false,
  )) {
    final name = path.basename(entity.path);
    final entityType = await FileSystemEntity.type(
      entity.path,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.link) {
      throw const ForbiddenError('Refusing to promote symlink.');
    }
    if (entityType == FileSystemEntityType.directory) {
      await _copyDirectoryRecursive(
        Directory(entity.path),
        Directory(path.join(destination.path, name)),
      );
    } else if (entityType == FileSystemEntityType.file) {
      await File(entity.path).copy(path.join(destination.path, name));
    }
  }
}

bool _isCrossDeviceError(FileSystemException error) {
  // EXDEV is 18 on Linux/macOS/BSD.
  return error.osError?.errorCode == 18;
}

String _randomToken() {
  final bytes = List<int>.generate(8, (_) => _secureRandom.nextInt(256));
  return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
}
