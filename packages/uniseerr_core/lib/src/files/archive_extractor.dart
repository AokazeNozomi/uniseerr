import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;

import '../errors/domain_errors.dart';
import 'archive_preflight.dart';
import 'external_archive_extractor.dart';
import 'process_runner.dart';
import 'zip_extractor.dart';

const Set<String> _zipExtensions = <String>{'.zip', '.cbz'};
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
    if (isRawSingleStreamCompressed(lowerName)) {
      throw UnsupportedMediaTypeError(
        'Unsupported single-stream compressed format: ${path.basename(archiveFile.path)}',
      );
    }
    if (_externalExtensions.contains(extension) ||
        isCompressedTarArchive(lowerName)) {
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

    await runInKillableIsolate(
      () => extractZipArchiveSync(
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
  }) =>
      extractExternalArchiveImpl(archiveFile, targetDirectory, quotas: quotas);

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
    return runInKillableIsolate(
      () => verifyExtractedTreeSync(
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
    int maxOutputBytes = defaultMaxCommandOutputBytes,
  }) => runCommandWithTimeout(
    executable,
    arguments,
    timeout: timeout,
    operation: operation,
    maxOutputBytes: maxOutputBytes,
  );
}
