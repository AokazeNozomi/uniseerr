import 'dart:io';
import 'dart:math';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/uniseerr_core.dart';

import 'archive_classifier.dart';
import 'asmr_work_scanner.dart';
import 'audio_processor.dart';

export 'asmr_work_scanner.dart' show ScannedWorkFolder;

/// Pure filesystem request describing a staged audio directory to promote into
/// `ASMR_DIR`.
@immutable
final class AsmrStageRequest {
  const AsmrStageRequest({
    this.providerId,
    required this.externalId,
    this.workCode,
    required this.title,
    this.circle,
    this.voiceActors = const <String>[],
    this.preferLossless = true,
    this.transcodeWavToFlac = true,
    this.stagingId,
    this.beforePublish,
    this.folderBelongsToOtherWork,
    this.reserveFolder,
    required this.sourceDirectory,
  });

  final String? providerId;
  final String externalId;
  final String? workCode;
  final String title;
  final String? circle;
  final List<String> voiceActors;
  final bool preferLossless;
  final bool transcodeWavToFlac;
  final String? stagingId;
  final void Function()? beforePublish;

  /// Optional callback returning `true` when [candidateFolderName] already
  /// belongs to a different `(provider_id, external_id)` work so promotion
  /// disambiguates deterministically instead of overwriting it.
  final bool Function(String candidateFolderName)? folderBelongsToOtherWork;

  /// Optional synchronous reservation hook returning `true` when
  /// [candidateFolderName] has been reserved for this promotion, or `false` if
  /// another work or in-flight import already claims it.
  final bool Function(String candidateFolderName)? reserveFolder;
  final Directory sourceDirectory;
}

/// Pure filesystem result returned after promoting a release into `ASMR_DIR`.
@immutable
final class AsmrStageResult {
  const AsmrStageResult({
    required this.relativePath,
    required this.targetDirectory,
    required this.trackCount,
    this.audioFormat,
    required this.scriptNames,
    required this.hasScripts,
    required this.hasExtras,
    required this.extrasCount,
    required this.warnings,
  });

  final String relativePath;
  final Directory targetDirectory;
  final int trackCount;
  final String? audioFormat;
  final List<String> scriptNames;
  final bool hasScripts;
  final bool hasExtras;
  final int extrasCount;
  final List<String> warnings;
}

/// Pure filesystem staging, classification, transcoding, tagging, promotion,
/// and folder scanning pipeline for `ASMR_DIR`.
final class AsmrImporter {
  AsmrImporter({required this.asmrDirectory, required this.audioProcessor});

  static final Random _random = Random.secure();
  final Set<String> _activeStagingNames = <String>{};
  final Set<String> _activeTargetFolders = <String>{};

  /// Basenames of in-flight staging directories currently being populated or
  /// promoted under `<ASMR_DIR>/.staging/`.
  Set<String> get activeStagingNames =>
      Set<String>.unmodifiable(_activeStagingNames);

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
    String? claimedFolderKey;

    try {
      await stagingDir.create(recursive: true);
      final relativeFiles = await collectSafeRelativeFiles(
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
      audioPaths.sort(compareNaturalPaths);
      scriptPaths.sort(compareNaturalPaths);
      extraPaths.sort(compareNaturalPaths);

      if (audioPaths.isEmpty) {
        throw const ValidationError(
          'No supported audio files were found in the release directory.',
        );
      }

      final stagedAudioNames = await _stageAudioTracks(
        request: request,
        audioPaths: audioPaths,
        stagingDir: stagingDir,
        warnings: warnings,
      );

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

      final promotedScriptNames = await _copyClassifiedFiles(
        sourceDirectory: request.sourceDirectory,
        stagingDir: stagingDir,
        subdirectoryName: '_scripts',
        relativePaths: scriptPaths,
      );
      await _copyClassifiedFiles(
        sourceDirectory: request.sourceDirectory,
        stagingDir: stagingDir,
        subdirectoryName: '_extras',
        relativePaths: extraPaths,
      );

      final folderName = _resolveTargetFolderName(request);
      claimedFolderKey = folderName.toLowerCase();
      final targetDirectory = Directory(
        resolvePathWithinRoot(asmrDirectory, folderName),
      );
      request.beforePublish?.call();
      await atomicPromoteDirectory(stagingDir, targetDirectory);

      return AsmrStageResult(
        relativePath: folderName,
        targetDirectory: targetDirectory,
        trackCount: stagedAudioNames.length,
        audioFormat: detectAudioFormatLabel(stagedAudioNames),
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
      if (claimedFolderKey != null) {
        _activeTargetFolders.remove(claimedFolderKey);
      }
    }
  }

  /// Scans top-level non-hidden work folders in [asmrDirectory].
  Future<List<ScannedWorkFolder>> scanWorkFolders() =>
      scanAsmrWorkFolders(asmrDirectory);

  Future<List<String>> _stageAudioTracks({
    required AsmrStageRequest request,
    required List<String> audioPaths,
    required Directory stagingDir,
    required List<String> warnings,
  }) async {
    final stagedNames = <String>[];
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
      final targetName = await allocateUniqueFileName(
        stagingDir,
        '$safeStem$targetExtension',
      );
      final targetFile = File(path.join(stagingDir.path, targetName));

      if (shouldTranscodeWav) {
        await audioProcessor.transcodeWavToFlac(sourceFile, targetFile);
      } else {
        await sourceFile.copy(targetFile.path);
      }
      stagedNames.add(targetName);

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
    return stagedNames;
  }

  Future<List<String>> _copyClassifiedFiles({
    required Directory sourceDirectory,
    required Directory stagingDir,
    required String subdirectoryName,
    required List<String> relativePaths,
  }) async {
    if (relativePaths.isEmpty) {
      return const <String>[];
    }
    final targetDir = Directory(path.join(stagingDir.path, subdirectoryName));
    await targetDir.create(recursive: true);
    final copiedNames = <String>[];
    for (final relativePath in relativePaths) {
      final sourceFile = File(
        resolvePathWithinRoot(sourceDirectory, relativePath),
      );
      final safeName = await allocateUniqueFileName(
        targetDir,
        sanitizeFilename(path.posix.basename(relativePath)),
      );
      await sourceFile.copy(path.join(targetDir.path, safeName));
      copiedNames.add(safeName);
    }
    return copiedNames;
  }

  String _resolveTargetFolderName(AsmrStageRequest request) {
    final baseName = buildWorkFolderName(
      providerId: request.providerId,
      externalId: request.externalId,
      workCode: request.workCode,
      circle: request.circle,
      title: request.title,
    );
    if (_tryClaimFolder(request, baseName)) {
      return baseName;
    }
    final providerId = request.providerId ?? 'local';
    final shortTag = formatWorkDisambiguator(providerId, request.externalId);
    final candidate = buildWorkFolderName(
      providerId: providerId,
      externalId: request.externalId,
      workCode: request.workCode,
      circle: request.circle,
      title: request.title,
      disambiguator: shortTag,
    );
    if (_tryClaimFolder(request, candidate)) {
      return candidate;
    }
    var suffix = 2;
    while (true) {
      final fallbackCandidate = buildWorkFolderName(
        providerId: providerId,
        externalId: request.externalId,
        workCode: request.workCode,
        circle: request.circle,
        title: request.title,
        disambiguator: '${shortTag}_$suffix',
      );
      if (_tryClaimFolder(request, fallbackCandidate)) {
        return fallbackCandidate;
      }
      suffix += 1;
    }
  }

  bool _tryClaimFolder(AsmrStageRequest request, String candidate) {
    final key = candidate.toLowerCase();
    if (_activeTargetFolders.contains(key)) {
      return false;
    }
    final reserve = request.reserveFolder;
    if (reserve != null) {
      if (!reserve(candidate)) {
        return false;
      }
      _activeTargetFolders.add(key);
      return true;
    }
    final conflicts = request.folderBelongsToOtherWork;
    if (conflicts != null && conflicts(candidate)) {
      return false;
    }
    _activeTargetFolders.add(key);
    return true;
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
}
