import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Stages completed external download directories or archives, rejecting
/// symlinks and enforcing cumulative loose-file and archive extraction quotas.
final class CompletedDownloadImporter {
  const CompletedDownloadImporter({
    required this.dataDirectory,
    required this.archiveExtractor,
    required this.archiveQuotas,
    required this.maxArchiveCount,
  });

  final Directory dataDirectory;
  final ArchiveExtractor? archiveExtractor;
  final ArchiveQuotas archiveQuotas;
  final int maxArchiveCount;

  /// Prepares [localPath] for import by extracting any archives (and copying
  /// loose sibling files within cumulative quotas) into a temporary directory
  /// under `<DATA_DIR>/.downloads/`, then invoking [onReady] with the directory
  /// to promote.
  Future<void> withPreparedDirectory({
    required String remoteRequestId,
    required String localPath,
    required void Function() assertActive,
    required Future<void> Function(Directory sourceDirectory) onReady,
  }) async {
    final entityType = await FileSystemEntity.type(
      localPath,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.link) {
      throw TerminalJobError(
        'Refusing to import symlinked download path "$localPath".',
      );
    }
    if (entityType == FileSystemEntityType.notFound) {
      throw TerminalJobError(
        'Completed download path "$localPath" does not exist.',
      );
    }

    final extractDir = Directory(
      resolvePathWithinRoot(
        dataDirectory,
        path.join('.downloads', '$remoteRequestId-extract'),
      ),
    );

    if (entityType == FileSystemEntityType.file) {
      if (!ArchiveExtractionSession.isSupportedArchivePath(localPath)) {
        throw TerminalJobError(
          'Completed download file "$localPath" is not a supported archive.',
        );
      }
      await _deleteDirectoryBestEffort(extractDir);
      await extractDir.create(recursive: true);
      try {
        final session = ArchiveExtractionSession(
          archiveExtractor: archiveExtractor,
          archiveQuotas: archiveQuotas,
          maxArchiveCount: maxArchiveCount,
        );
        await session.extractAll(
          <File>[File(localPath)],
          extractDir,
          deleteSourceArchives: false,
          assertActive: assertActive,
        );
        await onReady(extractDir);
      } finally {
        await _deleteDirectoryBestEffort(extractDir);
      }
      return;
    }

    if (entityType != FileSystemEntityType.directory) {
      throw TerminalJobError(
        'Completed download path "$localPath" is not a file or directory.',
      );
    }

    final sourceDirectory = Directory(localPath);
    final archiveFiles = <File>[];
    final looseFiles = <File>[];
    await for (final entity in sourceDirectory.list(
      recursive: true,
      followLinks: false,
    )) {
      final type = await FileSystemEntity.type(entity.path, followLinks: false);
      if (type == FileSystemEntityType.link) {
        throw TerminalJobError(
          'Refusing to import symlink inside download directory "${entity.path}".',
        );
      }
      if (type != FileSystemEntityType.file) {
        continue;
      }
      if (ArchiveExtractionSession.isSupportedArchivePath(entity.path)) {
        archiveFiles.add(File(entity.path));
      } else {
        looseFiles.add(File(entity.path));
      }
    }

    if (archiveFiles.isEmpty) {
      await onReady(sourceDirectory);
      return;
    }

    archiveFiles.sort((left, right) => left.path.compareTo(right.path));
    await _deleteDirectoryBestEffort(extractDir);
    await extractDir.create(recursive: true);
    try {
      var copiedFiles = 0;
      var copiedBytes = 0;
      for (final looseFile in looseFiles) {
        assertActive();
        copiedFiles += 1;
        if (copiedFiles > archiveQuotas.maxFiles) {
          throw TerminalJobError(
            'Download loose file count exceeded maximum limit '
            '(${archiveQuotas.maxFiles}).',
          );
        }
        final sourceStat = await looseFile.stat();
        if (sourceStat.size >
            archiveQuotas.maxUncompressedBytes - copiedBytes) {
          throw TerminalJobError(
            'Download loose file size exceeded uncompressed size quota '
            '(${archiveQuotas.maxUncompressedBytes} bytes).',
          );
        }
        final relative = path.relative(
          looseFile.path,
          from: sourceDirectory.path,
        );
        final destination = File(resolvePathWithinRoot(extractDir, relative));
        await destination.parent.create(recursive: true);
        await looseFile.copy(destination.path);
        final copiedLength = await destination.length();
        if (copiedLength > archiveQuotas.maxUncompressedBytes - copiedBytes) {
          throw TerminalJobError(
            'Download loose file size exceeded uncompressed size quota '
            '(${archiveQuotas.maxUncompressedBytes} bytes).',
          );
        }
        copiedBytes += copiedLength;
      }
      final remainingQuotas = ArchiveQuotas(
        maxFiles: archiveQuotas.maxFiles - copiedFiles,
        maxUncompressedBytes: archiveQuotas.maxUncompressedBytes - copiedBytes,
        listTimeout: archiveQuotas.listTimeout,
        extractTimeout: archiveQuotas.extractTimeout,
      );
      final session = ArchiveExtractionSession(
        archiveExtractor: archiveExtractor,
        archiveQuotas: remainingQuotas,
        maxArchiveCount: maxArchiveCount,
      );
      await session.extractAll(
        archiveFiles,
        extractDir,
        deleteSourceArchives: false,
        assertActive: assertActive,
      );
      await onReady(extractDir);
    } finally {
      await _deleteDirectoryBestEffort(extractDir);
    }
  }

  static Future<void> _deleteDirectoryBestEffort(Directory directory) async {
    if (await directory.exists()) {
      try {
        await directory.delete(recursive: true);
      } on FileSystemException {
        // Best-effort cleanup of temporary extraction directory.
      }
    }
  }
}
