import 'dart:io';

import 'package:path/path.dart' as path;

import '../../errors/domain_errors.dart';
import '../../files/archive_extractor.dart';
import '../../files/archive_preflight.dart';
import '../../files/path_safety.dart';

/// Non-retryable failure raised by background `*arr` job workers.
final class TerminalJobError implements Exception {
  const TerminalJobError(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Returns `true` when [error] represents a non-retryable background job
/// failure.
bool isTerminalJobError(Object error) =>
    error is TerminalJobError ||
    error is UnauthorizedError ||
    error is ForbiddenError ||
    error is ConflictError ||
    error is ValidationError ||
    error is UnsupportedMediaTypeError ||
    error is FormatException ||
    (error is UpstreamError && error.code == 'archive_quota_exceeded');

/// Extracts a batch of archives sequentially while enforcing cumulative archive
/// count, file-count, and uncompressed byte quotas plus symlink blocking and
/// optional cancellation checks before each archive.
final class ArchiveExtractionSession {
  const ArchiveExtractionSession({
    ArchiveExtractor? archiveExtractor,
    this.archiveQuotas = const ArchiveQuotas(),
    this.maxArchiveCount = defaultMaxArchiveCount,
  }) : _archiveExtractor = archiveExtractor ?? const ArchiveExtractor();

  static const int defaultMaxArchiveCount = 32;

  /// Supported archive extensions accepted by Inkarr and Phonarr workers.
  static const List<String> supportedArchiveExtensions = <String>[
    '.cbz',
    '.zip',
    '.7z',
    '.rar',
    '.tar',
    '.tar.gz',
    '.tgz',
    '.tar.bz2',
    '.tbz2',
    '.tar.xz',
    '.txz',
  ];

  final ArchiveExtractor _archiveExtractor;
  final ArchiveQuotas archiveQuotas;
  final int maxArchiveCount;

  /// Returns `true` when [filePath] ends with a supported archive extension.
  static bool isSupportedArchivePath(String filePath) {
    final lower = filePath.toLowerCase();
    return supportedArchiveExtensions.any(lower.endsWith);
  }

  /// Strips the matching supported archive suffix from [filePath]'s basename.
  static String archiveStem(String filePath) {
    final baseName = path.basename(filePath);
    final lower = baseName.toLowerCase();
    for (final extension in supportedArchiveExtensions) {
      if (lower.endsWith(extension)) {
        return baseName.substring(0, baseName.length - extension.length);
      }
    }
    return path.basenameWithoutExtension(baseName);
  }

  /// Extracts [archiveFiles] into numbered subdirectories beneath
  /// [extractionRoot], enforcing cumulative quotas across the entire batch.
  ///
  /// Invokes [assertActive] (when supplied) before each archive so callers can
  /// abort cleanly if a request is cancelled mid-batch.
  Future<void> extractAll(
    List<File> archiveFiles,
    Directory extractionRoot, {
    required bool deleteSourceArchives,
    void Function()? assertActive,
  }) async {
    if (archiveFiles.length > maxArchiveCount) {
      throw TerminalJobError(
        'Download exceeded maximum archive count ($maxArchiveCount).',
      );
    }
    var remainingFiles = archiveQuotas.maxFiles;
    var remainingBytes = archiveQuotas.maxUncompressedBytes;

    for (var index = 0; index < archiveFiles.length; index++) {
      assertActive?.call();
      final archiveFile = archiveFiles[index];
      if (remainingFiles <= 0 || remainingBytes <= 0) {
        throw TerminalJobError(
          'Cumulative extracted archive quota exhausted before extracting '
          '"${path.basename(archiveFile.path)}".',
        );
      }
      final sanitizedStem = sanitizePathSegment(
        archiveStem(archiveFile.path),
        fallback: 'archive',
      );
      final baseSubdirectoryName =
          '${index.toString().padLeft(3, '0')}_$sanitizedStem';
      var candidateName = baseSubdirectoryName;
      var candidatePath = await resolvePathWithinRootAsync(
        extractionRoot,
        candidateName,
      );
      var suffix = 1;
      while (await FileSystemEntity.type(candidatePath, followLinks: false) !=
          FileSystemEntityType.notFound) {
        candidateName = '${baseSubdirectoryName}_$suffix';
        candidatePath = await resolvePathWithinRootAsync(
          extractionRoot,
          candidateName,
        );
        suffix += 1;
      }
      final targetSubdirectory = Directory(candidatePath);
      await targetSubdirectory.create(recursive: true);

      final remainingQuotas = ArchiveQuotas(
        maxFiles: remainingFiles,
        maxUncompressedBytes: remainingBytes,
        listTimeout: archiveQuotas.listTimeout,
        extractTimeout: archiveQuotas.extractTimeout,
      );
      try {
        await _archiveExtractor.extract(
          archiveFile,
          targetSubdirectory,
          quotas: remainingQuotas,
        );
      } on UpstreamError catch (error) {
        if (error.code == 'archive_quota_exceeded') {
          throw TerminalJobError(error.message);
        }
        rethrow;
      }

      var extractedFiles = 0;
      var extractedBytes = 0;
      await for (final entity in targetSubdirectory.list(
        recursive: true,
        followLinks: false,
      )) {
        final entityType = await FileSystemEntity.type(
          entity.path,
          followLinks: false,
        );
        if (entityType == FileSystemEntityType.link) {
          throw TerminalJobError(
            'Refusing to import symlink extracted from archive '
            '"${path.basename(archiveFile.path)}".',
          );
        }
        if (entityType != FileSystemEntityType.file) {
          continue;
        }
        extractedFiles += 1;
        if (extractedFiles > remainingFiles) {
          throw TerminalJobError(
            'Cumulative extracted archive file count exceeded limit '
            '(${archiveQuotas.maxFiles}).',
          );
        }
        final fileLength = await File(entity.path).length();
        if (fileLength > remainingBytes - extractedBytes) {
          throw TerminalJobError(
            'Cumulative extracted archive size exceeded limit '
            '(${archiveQuotas.maxUncompressedBytes} bytes).',
          );
        }
        extractedBytes += fileLength;
      }

      remainingFiles -= extractedFiles;
      remainingBytes -= extractedBytes;
      if (deleteSourceArchives) {
        await archiveFile.delete();
      }
    }
  }
}
