import 'dart:io';
import 'dart:math';

import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/jellyfin_notifier.dart';
import '../clients/keigosub_client.dart';
import '../storage/phonarr_database.dart';
import '../storage/phonarr_models.dart';
import 'archive_classifier.dart';
import 'audio_processor.dart';

/// Input metadata describing a staged audio directory to import into `ASMR_DIR`.
@immutable
final class AsmrImportRequest {
  const AsmrImportRequest({
    required this.providerId,
    required this.externalId,
    this.workCode,
    required this.title,
    this.circle,
    this.voiceActors = const <String>[],
    this.tags = const <String>[],
    this.isAdult = false,
    this.beforePublish,
    required this.sourceDirectory,
    this.sourceLanguage,
    this.targetLanguage,
    this.lrcMode,
  });

  final String providerId;
  final String externalId;
  final String? workCode;
  final String title;
  final String? circle;
  final List<String> voiceActors;
  final List<String> tags;
  final bool isAdult;
  final void Function()? beforePublish;
  final Directory sourceDirectory;
  final String? sourceLanguage;
  final String? targetLanguage;
  final String? lrcMode;
}

/// Result produced after atomically promoting an ASMR work into the library.
@immutable
final class AsmrImportResult {
  const AsmrImportResult({
    required this.workRecord,
    required this.targetDirectory,
    required this.keigosubJobSubmitted,
    required this.warnings,
  });

  final AsmrWorkRecord workRecord;
  final Directory targetDirectory;
  final bool keigosubJobSubmitted;
  final List<String> warnings;
}

/// Stages, classifies, transcodes, tags, promotes, indexes, and notifies
/// Jellyfin/KeigoSub for ASMR/voicework releases.
final class AsmrImporter {
  AsmrImporter({
    required this.asmrDirectory,
    required this.database,
    required this.audioProcessor,
    required this.jellyfinNotifier,
    required this.keigoSubClient,
    Logger? logger,
  }) : _logger = logger ?? Logger('phonarr.importer');

  static final Random _random = Random.secure();
  static final RegExp _numberChunkPattern = RegExp(r'(\d+|\D+)');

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
  final PhonarrDatabase database;
  final AudioProcessor audioProcessor;
  final JellyfinNotifier jellyfinNotifier;
  final KeigoSubClient keigoSubClient;
  final Logger _logger;

  /// Imports [request] atomically into [asmrDirectory].
  Future<AsmrImportResult> importWork(AsmrImportRequest request) async {
    final warnings = <String>[];
    await asmrDirectory.create(recursive: true);
    applyContainerPermissions(asmrDirectory.path, isDirectory: true);

    final stagingRoot = Directory(path.join(asmrDirectory.path, '.staging'));
    await stagingRoot.create(recursive: true);
    final token = List<int>.generate(
      8,
      (_) => _random.nextInt(256),
    ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
    final stagingDir = Directory(path.join(stagingRoot.path, token));
    await stagingDir.create(recursive: true);

    try {
      final preferLossless = database.settings.getBool(
        'preferLossless',
        defaultValue: true,
      );
      final transcodeWavToFlac = database.settings.getBool(
        'transcodeWavToFlac',
        defaultValue: true,
      );
      final effectiveLrcMode =
          request.lrcMode ?? database.settings.getDefaultLrcMode();

      final relativeFiles = await _collectSafeRelativeFiles(
        request.sourceDirectory,
      );
      final dedupedPaths = preferLossless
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
        final shouldTranscodeWav = extension == '.wav' && transcodeWavToFlac;
        final targetExtension = shouldTranscodeWav ? '.flac' : extension;
        final targetName = _allocateUniqueName(
          stagingDir,
          '$safeStem$targetExtension',
        );
        final targetFile = File(path.join(stagingDir.path, targetName));

        if (shouldTranscodeWav) {
          await audioProcessor.transcodeWavToFlac(sourceFile, targetFile);
        } else {
          await sourceFile.copy(targetFile.path);
          applyContainerPermissions(targetFile.path);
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
          final safeName = _allocateUniqueName(
            scriptsDir,
            sanitizeFilename(path.posix.basename(relativeScript)),
          );
          final destination = File(path.join(scriptsDir.path, safeName));
          await sourceFile.copy(destination.path);
          applyContainerPermissions(destination.path);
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
          final safeName = _allocateUniqueName(
            extrasDir,
            sanitizeFilename(path.posix.basename(relativeExtra)),
          );
          final destination = File(path.join(extrasDir.path, safeName));
          await sourceFile.copy(destination.path);
          applyContainerPermissions(destination.path);
        }
      }

      final folderName = _buildWorkFolderName(request);
      final targetDirectory = Directory(
        resolvePathWithinRoot(asmrDirectory, folderName),
      );
      request.beforePublish?.call();
      await atomicPromoteDirectory(stagingDir, targetDirectory);

      final workRecord = AsmrWorkRecord(
        externalId: request.externalId,
        providerId: request.providerId,
        workCode: request.workCode,
        title: request.title,
        circle: request.circle,
        voiceActors: request.voiceActors,
        tags: request.tags,
        isAdult: request.isAdult,
        relativePath: folderName,
        trackCount: audioPaths.length,
        hasScripts: scriptPaths.isNotEmpty,
        hasExtras: extraPaths.isNotEmpty,
        extrasCount: extraPaths.length,
        updatedAt: DateTime.now().toUtc().toIso8601String(),
      );
      database.works.upsert(workRecord);
      jellyfinNotifier.scheduleRefresh();

      var keigosubSubmitted = false;
      if (keigoSubClient.isConfigured) {
        try {
          final promotedScriptPaths = promotedScriptNames
              .map((name) => path.join(targetDirectory.path, '_scripts', name))
              .toList(growable: false);
          await keigoSubClient.submitJob(
            externalId: request.workCode ?? request.externalId,
            targetPath: targetDirectory.path,
            title: request.title,
            groupName: request.circle,
            castNames: request.voiceActors,
            scriptPaths: promotedScriptPaths,
            sourceLanguage: request.sourceLanguage,
            targetLanguage: request.targetLanguage,
            lrcMode: effectiveLrcMode,
          );
          keigosubSubmitted = true;
        } on DomainError catch (error) {
          _logger.warning(
            'KeigoSub job submission failed for ${request.externalId}: '
            '${error.message}',
          );
          warnings.add('KeigoSub submission skipped: ${error.message}');
        }
      }

      return AsmrImportResult(
        workRecord: workRecord,
        targetDirectory: targetDirectory,
        keigosubJobSubmitted: keigosubSubmitted,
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
    }
  }

  /// Scans top-level work folders in [asmrDirectory] and upserts them into
  /// `asmr_works`. Skips hidden folders such as `.staging`.
  Future<int> scanLibrary() async {
    if (!await asmrDirectory.exists()) {
      return 0;
    }
    var scannedCount = 0;
    final now = DateTime.now().toUtc().toIso8601String();
    await for (final entity in asmrDirectory.list(
      recursive: false,
      followLinks: false,
    )) {
      if (FileSystemEntity.typeSync(entity.path, followLinks: false) !=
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
        if (FileSystemEntity.typeSync(child.path, followLinks: false) !=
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
          FileSystemEntity.typeSync(scriptsDir.path, followLinks: false) ==
              FileSystemEntityType.directory;
      var extrasCount = 0;
      if (await extrasDir.exists() &&
          FileSystemEntity.typeSync(extrasDir.path, followLinks: false) ==
              FileSystemEntityType.directory) {
        await for (final extra in extrasDir.list(
          recursive: true,
          followLinks: false,
        )) {
          if (FileSystemEntity.typeSync(extra.path, followLinks: false) ==
              FileSystemEntityType.file) {
            extrasCount += 1;
          }
        }
      }

      final identity = await ProviderExtension.identify(name);
      final workCode = identity?.externalId;
      final externalId = workCode ?? sanitizePathSegment(name, fallback: name);
      final existing = database.works.findByExternalId(externalId);
      database.works.upsert(
        AsmrWorkRecord(
          externalId: existing?.externalId ?? externalId,
          providerId: existing?.providerId ?? identity?.providerId ?? 'local',
          workCode: existing?.workCode ?? workCode,
          title: existing?.title ?? name,
          circle: existing?.circle,
          voiceActors: existing?.voiceActors ?? const <String>[],
          tags: existing?.tags ?? const <String>[],
          isAdult: existing?.isAdult ?? false,
          relativePath: name,
          trackCount: trackCount,
          hasScripts: hasScripts,
          hasExtras: extrasCount > 0,
          extrasCount: extrasCount,
          jellyfinItemId: existing?.jellyfinItemId,
          updatedAt: now,
        ),
      );
      scannedCount += 1;
    }
    if (scannedCount > 0) {
      jellyfinNotifier.scheduleRefresh();
    }
    return scannedCount;
  }

  Future<List<String>> _collectSafeRelativeFiles(Directory root) async {
    if (!await root.exists()) {
      throw NotFoundError('Source directory does not exist: ${root.path}');
    }
    final canonicalRoot = path.normalize(root.resolveSymbolicLinksSync());
    final canonicalRootDir = Directory(canonicalRoot);
    final files = <String>[];
    await for (final entity in canonicalRootDir.list(
      recursive: true,
      followLinks: false,
    )) {
      final entityType = FileSystemEntity.typeSync(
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

  static String _buildWorkFolderName(AsmrImportRequest request) {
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

  static String _allocateUniqueName(Directory parent, String desiredName) {
    final candidate = File(path.join(parent.path, desiredName));
    if (!candidate.existsSync()) {
      return desiredName;
    }
    final extension = path.extension(desiredName);
    final stem = path.basenameWithoutExtension(desiredName);
    var suffix = 2;
    while (true) {
      final next = '${stem}_$suffix$extension';
      if (!File(path.join(parent.path, next)).existsSync()) {
        return next;
      }
      suffix += 1;
    }
  }
}
