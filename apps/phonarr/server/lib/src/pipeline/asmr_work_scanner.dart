import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'archive_classifier.dart';

/// Summary of a single top-level work folder discovered during a filesystem
/// scan of `ASMR_DIR`.
@immutable
final class ScannedWorkFolder {
  const ScannedWorkFolder({
    required this.relativePath,
    this.workCode,
    required this.trackCount,
    this.audioFormat,
    required this.hasScripts,
    required this.hasExtras,
    required this.extrasCount,
  });

  final String relativePath;
  final String? workCode;
  final int trackCount;
  final String? audioFormat;
  final bool hasScripts;
  final bool hasExtras;
  final int extrasCount;
}

/// Returns an uppercase audio format label (such as `'FLAC'` or `'MP3'`) for
/// [audioPaths], `'MIXED'` when multiple distinct extensions exist, or `null`
/// when [audioPaths] has no recognized extension.
String? detectAudioFormatLabel(Iterable<String> audioPaths) {
  final extensions = <String>{};
  for (final filePath in audioPaths) {
    final extension = path.extension(filePath).trim().toLowerCase();
    if (extension.isEmpty) {
      continue;
    }
    final label = extension.startsWith('.')
        ? extension.substring(1)
        : extension;
    if (label.isNotEmpty) {
      extensions.add(label.toUpperCase());
    }
  }
  if (extensions.isEmpty) {
    return null;
  }
  return extensions.length == 1 ? extensions.single : 'MIXED';
}

final RegExp _numberChunkPattern = RegExp(r'(\d+|\D+)');

/// Compares filenames using natural numeric chunk ordering.
int compareNaturalPaths(String left, String right) {
  final leftChunks = _numberChunkPattern
      .allMatches(left.toLowerCase())
      .map((match) => match.group(0)!)
      .toList(growable: false);
  final rightChunks = _numberChunkPattern
      .allMatches(right.toLowerCase())
      .map((match) => match.group(0)!)
      .toList(growable: false);
  final minLength = leftChunks.length < rightChunks.length
      ? leftChunks.length
      : rightChunks.length;
  for (var index = 0; index < minLength; index++) {
    final leftChunk = leftChunks[index];
    final rightChunk = rightChunks[index];
    final leftNumber = int.tryParse(leftChunk);
    final rightNumber = int.tryParse(rightChunk);
    final comparison = (leftNumber != null && rightNumber != null)
        ? leftNumber.compareTo(rightNumber)
        : leftChunk.compareTo(rightChunk);
    if (comparison != 0) {
      return comparison;
    }
  }
  return leftChunks.length.compareTo(rightChunks.length);
}

/// Computes a deterministic short disambiguation suffix from
/// ([providerId], [externalId]).
String formatWorkDisambiguator(
  String providerId,
  String externalId, {
  int length = 8,
}) => sha256Hex('$providerId\x00$externalId').substring(0, length);

/// Builds a sanitized top-level folder name inside `ASMR_DIR`, optionally
/// appending a deterministic `(providerId, externalId)` suffix when colliding
/// with a different work.
String buildWorkFolderName({
  String? providerId,
  required String externalId,
  String? workCode,
  String? circle,
  required String title,
  String? disambiguator,
}) {
  final prefix = workCode != null && workCode.isNotEmpty
      ? '[$workCode] '
      : (circle != null && circle.isNotEmpty ? '[$circle] ' : '');
  final suffix = disambiguator == null ? '' : ' [$disambiguator]';
  final baseBudget = 120 - suffix.length;
  final fallback = sanitizePathSegment(
    externalId,
    maxBytes: baseBudget > 0 ? baseBudget : 120,
    fallback: 'work',
  );
  final base = sanitizePathSegment(
    '$prefix$title',
    maxBytes: baseBudget > 0 ? baseBudget : 120,
    fallback: fallback,
  );
  return suffix.isEmpty ? base : '$base$suffix';
}

/// Builds a sanitized CBZ archive filename for a work's `_extras/` export,
/// optionally appending a deterministic `(providerId, externalId)` suffix.
String buildExtrasCbzFileName({
  required String providerId,
  required String externalId,
  String? workCode,
  required String title,
  bool disambiguate = false,
}) {
  final prefix = workCode != null && workCode.isNotEmpty ? '[$workCode] ' : '';
  final tag = disambiguate
      ? ' [${formatWorkDisambiguator(providerId, externalId)}]'
      : '';
  const trailing = ' - Extras.cbz';
  final stemBudget = 160 - tag.length - trailing.length;
  final fallback = sanitizePathSegment(
    externalId,
    maxBytes: stemBudget,
    fallback: 'work',
  );
  final stem = sanitizePathSegment(
    '$prefix$title',
    maxBytes: stemBudget,
    fallback: fallback,
  );
  return sanitizeFilename('$stem$tag$trailing', fallback: '$fallback$trailing');
}

/// Walks [root] without following symlinks, throwing [ForbiddenError] if any
/// symlink is encountered, and returns normalized relative file paths.
Future<List<String>> collectSafeRelativeFiles(Directory root) async {
  if (!await root.exists()) {
    throw NotFoundError('Source directory does not exist: ${root.path}');
  }
  final canonicalRoot = path.normalize(await root.resolveSymbolicLinks());
  final canonicalRootDir = Directory(canonicalRoot);
  final files = <String>[];
  await for (final entity in canonicalRootDir.list(
    recursive: true,
    followLinks: false,
  )) {
    final entityType = await FileSystemEntity.type(
      entity.path,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.link) {
      throw const ForbiddenError('Refusing to import symlink inside release.');
    }
    if (entityType != FileSystemEntityType.file) {
      continue;
    }
    final relative = path.relative(
      path.normalize(entity.path),
      from: canonicalRoot,
    );
    final normalized = relative.replaceAll(r'\', '/');
    resolvePathWithinRoot(canonicalRootDir, normalized);
    files.add(normalized);
  }
  return files;
}

/// Allocates a collision-free filename inside [parent].
Future<String> allocateUniqueFileName(
  Directory parent,
  String desiredName,
) async {
  final candidate = File(path.join(parent.path, desiredName));
  if (!await candidate.exists()) {
    return desiredName;
  }
  final extension = path.extension(desiredName);
  final stem = path.basenameWithoutExtension(desiredName);
  var suffix = 2;
  while (true) {
    final next = '${stem}_$suffix$extension';
    if (!await File(path.join(parent.path, next)).exists()) {
      return next;
    }
    suffix += 1;
  }
}

/// Scans top-level non-hidden work folders in [asmrDirectory].
Future<List<ScannedWorkFolder>> scanAsmrWorkFolders(
  Directory asmrDirectory,
) async {
  if (!await asmrDirectory.exists()) {
    return const <ScannedWorkFolder>[];
  }
  final folders = <ScannedWorkFolder>[];
  await for (final entity in asmrDirectory.list(
    recursive: false,
    followLinks: false,
  )) {
    if (await FileSystemEntity.type(entity.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      continue;
    }
    final name = path.basename(entity.path);
    if (name.startsWith('.')) {
      continue;
    }
    final workDir = Directory(entity.path);
    final audioPaths = <String>[];
    await for (final child in workDir.list(
      recursive: false,
      followLinks: false,
    )) {
      if (await FileSystemEntity.type(child.path, followLinks: false) !=
          FileSystemEntityType.file) {
        continue;
      }
      final extension = path.extension(child.path).toLowerCase();
      if (ArchiveClassifier.allAudioExtensions.contains(extension)) {
        audioPaths.add(child.path);
      }
    }
    final scriptsDir = Directory(path.join(workDir.path, '_scripts'));
    final hasScripts = await _directoryContainsRegularFile(scriptsDir);
    final extrasDir = Directory(path.join(workDir.path, '_extras'));
    var extrasCount = 0;
    if (await extrasDir.exists() &&
        await FileSystemEntity.type(extrasDir.path, followLinks: false) ==
            FileSystemEntityType.directory) {
      await for (final extra in extrasDir.list(
        recursive: true,
        followLinks: false,
      )) {
        if (await FileSystemEntity.type(extra.path, followLinks: false) ==
            FileSystemEntityType.file) {
          extrasCount += 1;
        }
      }
    }

    folders.add(
      ScannedWorkFolder(
        relativePath: name,
        workCode: extractWorkCode(name),
        trackCount: audioPaths.length,
        audioFormat: detectAudioFormatLabel(audioPaths),
        hasScripts: hasScripts,
        hasExtras: extrasCount > 0,
        extrasCount: extrasCount,
      ),
    );
  }
  return folders;
}

Future<bool> _directoryContainsRegularFile(Directory directory) async {
  if (!await directory.exists() ||
      await FileSystemEntity.type(directory.path, followLinks: false) !=
          FileSystemEntityType.directory) {
    return false;
  }
  await for (final entry in directory.list(
    recursive: false,
    followLinks: false,
  )) {
    if (await FileSystemEntity.type(entry.path, followLinks: false) ==
        FileSystemEntityType.file) {
      return true;
    }
  }
  return false;
}
