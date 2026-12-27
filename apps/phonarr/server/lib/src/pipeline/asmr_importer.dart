import 'dart:io';
import 'dart:math';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'archive_classifier.dart';
import 'audio_processor.dart';

/// Pure filesystem request describing a staged audio directory to promote into
/// `ASMR_DIR`.
@immutable
final class AsmrStageRequest {
  const AsmrStageRequest({
    required this.externalId,
    this.workCode,
    required this.title,
    this.circle,
    this.voiceActors = const <String>[],
    this.preferLossless = true,
    this.transcodeWavToFlac = true,
    this.stagingId,
    this.beforePublish,
    required this.sourceDirectory,
  });

  final String externalId;
  final String? workCode;
  final String title;
  final String? circle;
  final List<String> voiceActors;
  final bool preferLossless;
  final bool transcodeWavToFlac;
  final String? stagingId;
  final void Function()? beforePublish;
  final Directory sourceDirectory;
}

/// Pure filesystem result returned after promoting a release into `ASMR_DIR`.
@immutable
final class AsmrStageResult {
  const AsmrStageResult({
    required this.relativePath,
    required this.targetDirectory,
    required this.trackCount,
    required this.scriptNames,
    required this.hasScripts,
    required this.hasExtras,
    required this.extrasCount,
    required this.warnings,
  });

  final String relativePath;
  final Directory targetDirectory;
  final int trackCount;
  final List<String> scriptNames;
  final bool hasScripts;
  final bool hasExtras;
  final int extrasCount;
  final List<String> warnings;
}

/// Summary of a single top-level work folder discovered during a filesystem
/// scan of `ASMR_DIR`.
@immutable
final class ScannedWorkFolder {
  const ScannedWorkFolder({
    required this.relativePath,
    this.workCode,
    required this.trackCount,
    required this.hasScripts,
    required this.hasExtras,
    required this.extrasCount,
  });

  final String relativePath;
  final String? workCode;
  final int trackCount;
  final bool hasScripts;
  final bool hasExtras;
  final int extrasCount;
}

/// Pure filesystem staging, classification, transcoding, tagging, promotion,
/// and folder scanning pipeline for `ASMR_DIR`.
final class AsmrImporter {
  AsmrImporter({required this.asmrDirectory, required this.audioProcessor});

  static final Random _random = Random.secure();
  static final RegExp _numberChunkPattern = RegExp(r'(\d+|\D+)');
  final Set<String> _activeStagingNames = <String>{};

  /// Basenames of in-flight staging directories currently being populated or
  /// promoted under `<ASMR_DIR>/.staging/`.
  Set<String> get activeStagingNames =>
      Set<String>.unmodifiable(_activeStagingNames);

  static int _compareNatural(String left, String right) {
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
      final a = leftChunks[index];
      final b = rightChunks[index];
      final aNum = int.tryParse(a);
      final bNum = int.tryParse(b);
      final cmp = (aNum != null && bNum != null)
          ? aNum.compareTo(bNum)
          : a.compareTo(b);
      if (cmp != 0) {
        return cmp;
      }
    }
    return leftChunks.length.compareTo(rightChunks.length);
  }

  final Directory asmrDirectory;
  final AudioProcessor audioProcessor;

  /// Stages, classifies, transcodes, tags, and atomically promotes [request]
  /// into [asmrDirectory].
  Future<AsmrStageResult> stageAndPromoteWork(AsmrStageRequest request) async {
    final warnings = <String>[];
    await asmrDirectory.create(recursive: true);
    await applyContainerPermissionsAsync(asmrDirectory.path, isDirectory: true);

    final stagingRoot = Directory(path.join(asmrDirectory.path, '.staging'));
    await stagingRoot.create(recursive: true);
    final token = _allocateStagingToken(request.stagingId);
    final stagingDir = Directory(path.join(stagingRoot.path, token));

    try {
      await stagingDir.create(recursive: true);
      final relativeFiles = await _collectSafeRelativeFiles(
        request.sourceDirectory,
      );
      final dedupedPaths = request.preferLossless
          ? ArchiveClassifier.pruneRedundantLossyPaths(relativeFiles)
          : relativeFiles;

      final audioPaths = <String>[];
      final scriptPaths = <String>[];
      final extraPaths = <String>[];
      String? coverCandidate;
      String? fallbackRasterExtra;

      for (final relativePath in dedupedPaths) {
        final kind = ArchiveClassifier.classifyPath(relativePath);
        switch (kind) {
          case ClassifiedFileKind.audio:
            audioPaths.add(relativePath);
          case ClassifiedFileKind.script:
            scriptPaths.add(relativePath);
          case ClassifiedFileKind.extra:
            extraPaths.add(relativePath);
            final extension = path.posix.extension(relativePath.toLowerCase());
            if (fallbackRasterExtra == null &&
                ArchiveClassifier.imageExtensions.contains(extension)) {
              fallbackRasterExtra = relativePath;
            }
          case ClassifiedFileKind.cover:
            coverCandidate ??= relativePath;
          case ClassifiedFileKind.ignored:
            break;
        }
      }
      audioPaths.sort(_compareNatural);
      scriptPaths.sort(_compareNatural);
      extraPaths.sort(_compareNatural);

      if (audioPaths.isEmpty) {
        throw const ValidationError(
          'No supported audio files were found in the release directory.',
        );
      }

      final artistLabel = request.voiceActors.isNotEmpty
          ? request.voiceActors.join(', ')
          : request.circle;

      var trackIndex = 0;
      for (final relativeAudio in audioPaths) {
        trackIndex += 1;
        final sourceFile = File(
          resolvePathWithinRoot(request.sourceDirectory, relativeAudio),
        );
        final extension = path.posix.extension(relativeAudio.toLowerCase());
        final rawStem = path.posix.basenameWithoutExtension(relativeAudio);
        final safeStem = sanitizePathSegment(
          rawStem,
          fallback: 'track_$trackIndex',
        );
        final shouldTranscodeWav =
            extension == '.wav' && request.transcodeWavToFlac;
        final targetExtension = shouldTranscodeWav ? '.flac' : extension;
        final targetName = await _allocateUniqueName(
          stagingDir,
          '$safeStem$targetExtension',
        );
        final targetFile = File(path.join(stagingDir.path, targetName));

        if (shouldTranscodeWav) {
          await audioProcessor.transcodeWavToFlac(sourceFile, targetFile);
        } else {
          await sourceFile.copy(targetFile.path);
        }

        if (targetExtension == '.flac' ||
            targetExtension == '.mp3' ||
            targetExtension == '.m4a' ||
            targetExtension == '.ogg' ||
            targetExtension == '.opus') {
          try {
            await audioProcessor.tagAudioFile(
              targetFile,
              AudioTrackMetadata(
                title: rawStem,
                artist: artistLabel,
                album: request.title,
                albumArtist: request.circle ?? artistLabel,
                trackNumber: trackIndex,
              ),
            );
          } on DomainError catch (error) {
            warnings.add('Tagging skipped for $targetName: ${error.message}');
          }
        }
      }

      final effectiveCover = coverCandidate ?? fallbackRasterExtra;
      if (effectiveCover != null) {
        final coverSource = File(
          resolvePathWithinRoot(request.sourceDirectory, effectiveCover),
        );
        final targetCover = File(path.join(stagingDir.path, 'folder.jpg'));
        try {
          await audioProcessor.sanitizeCoverToJpeg(coverSource, targetCover);
        } on DomainError catch (error) {
          warnings.add('Cover sanitization failed: ${error.message}');
        }
      }

      final promotedScriptNames = <String>[];
      if (scriptPaths.isNotEmpty) {
        final scriptsDir = Directory(path.join(stagingDir.path, '_scripts'));
        await scriptsDir.create(recursive: true);
        for (final relativeScript in scriptPaths) {
          final sourceFile = File(
            resolvePathWithinRoot(request.sourceDirectory, relativeScript),
          );
          final safeName = await _allocateUniqueName(
            scriptsDir,
            sanitizeFilename(path.posix.basename(relativeScript)),
          );
          final destination = File(path.join(scriptsDir.path, safeName));
          await sourceFile.copy(destination.path);
          promotedScriptNames.add(safeName);
        }
      }

      if (extraPaths.isNotEmpty) {
        final extrasDir = Directory(path.join(stagingDir.path, '_extras'));
        await extrasDir.create(recursive: true);
        for (final relativeExtra in extraPaths) {
          final sourceFile = File(
            resolvePathWithinRoot(request.sourceDirectory, relativeExtra),
          );
          final safeName = await _allocateUniqueName(
            extrasDir,
            sanitizeFilename(path.posix.basename(relativeExtra)),
          );
          final destination = File(path.join(extrasDir.path, safeName));
          await sourceFile.copy(destination.path);
        }
      }

      final folderName = _buildWorkFolderName(request);
      final targetDirectory = Directory(
        resolvePathWithinRoot(asmrDirectory, folderName),
      );
      request.beforePublish?.call();
      await atomicPromoteDirectory(stagingDir, targetDirectory);

      return AsmrStageResult(
        relativePath: folderName,
        targetDirectory: targetDirectory,
        trackCount: audioPaths.length,
        scriptNames: List<String>.unmodifiable(promotedScriptNames),
        hasScripts: scriptPaths.isNotEmpty,
        hasExtras: extraPaths.isNotEmpty,
        extrasCount: extraPaths.length,
        warnings: warnings,
      );
    } catch (_) {
      if (await stagingDir.exists()) {
        try {
          await stagingDir.delete(recursive: true);
        } on FileSystemException {
          // Best-effort cleanup of failed staging directory.
        }
      }
      rethrow;
    } finally {
      _activeStagingNames.remove(token);
    }
  }

  String _allocateStagingToken(String? stagingId) {
    final trimmed = stagingId?.trim();
    if (trimmed != null && trimmed.isNotEmpty) {
      final candidate = sanitizePathSegment(
        trimmed,
        maxBytes: 80,
        fallback: '',
      );
      if (candidate.isNotEmpty &&
          !candidate.startsWith('.') &&
          _activeStagingNames.add(candidate)) {
        return candidate;
      }
    }
    while (true) {
      final candidate = _generateStagingToken();
      if (_activeStagingNames.add(candidate)) {
        return candidate;
      }
    }
  }

  static String _generateStagingToken() => List<int>.generate(
    8,
    (_) => _random.nextInt(256),
  ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

  /// Scans top-level non-hidden work folders in [asmrDirectory].
  Future<List<ScannedWorkFolder>> scanWorkFolders() async {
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
      var trackCount = 0;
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
          trackCount += 1;
        }
      }
      final scriptsDir = Directory(path.join(workDir.path, '_scripts'));
      final extrasDir = Directory(path.join(workDir.path, '_extras'));
      final hasScripts =
          await scriptsDir.exists() &&
          await FileSystemEntity.type(scriptsDir.path, followLinks: false) ==
              FileSystemEntityType.directory;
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
          trackCount: trackCount,
          hasScripts: hasScripts,
          hasExtras: extrasCount > 0,
          extrasCount: extrasCount,
        ),
      );
    }
    return folders;
  }

  Future<List<String>> _collectSafeRelativeFiles(Directory root) async {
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
        throw const ForbiddenError(
          'Refusing to import symlink inside release.',
        );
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

  static String _buildWorkFolderName(AsmrStageRequest request) {
    final prefix = request.workCode != null && request.workCode!.isNotEmpty
        ? '[${request.workCode!}] '
        : (request.circle != null && request.circle!.isNotEmpty
              ? '[${request.circle!}] '
              : '');
    return sanitizePathSegment(
      '$prefix${request.title}',
      maxBytes: 120,
      fallback: sanitizePathSegment(request.externalId, fallback: 'work'),
    );
  }

  static Future<String> _allocateUniqueName(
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
}
