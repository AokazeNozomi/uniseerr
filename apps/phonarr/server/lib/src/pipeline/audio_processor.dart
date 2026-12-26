import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/uniseerr_core.dart';

/// Injectable process execution signature enabling unit tests without `ffmpeg`
/// or `metaflac` installed.
typedef CommandRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
);

/// Normalized audio tag metadata written to promoted tracks.
@immutable
final class AudioTrackMetadata {
  const AudioTrackMetadata({
    this.title,
    this.artist,
    this.album,
    this.albumArtist,
    this.trackNumber,
  });

  final String? title;
  final String? artist;
  final String? album;
  final String? albumArtist;
  final int? trackNumber;
}

/// Bounded-concurrency audio transcoding, tagging, and cover sanitization
/// pipeline wrapping `ffmpeg` and `metaflac`.
final class AudioProcessor {
  AudioProcessor({
    CommandRunner? commandRunner,
    this.ffmpegExecutable = 'ffmpeg',
    this.metaflacExecutable = 'metaflac',
    int maxConcurrentFfmpeg = 2,
    this.maxCoverInputBytes = defaultMaxCoverInputBytes,
    this.transcodeTimeout = defaultTranscodeTimeout,
    this.metadataTimeout = defaultMetadataTimeout,
  }) : _customCommandRunner = commandRunner,
       _gate = ConcurrencyGate(maxConcurrentFfmpeg);

  static const int defaultMaxCoverInputBytes = 25 * 1024 * 1024;
  static const int _maxCapturedOutputBytes = 1024 * 1024;
  static const Duration defaultTranscodeTimeout = Duration(minutes: 10);
  static const Duration defaultMetadataTimeout = Duration(seconds: 60);
  static final RegExp _unsafeTagChars = RegExp(r'[\x00\r\n]');
  static final Random _random = Random.secure();

  final CommandRunner? _customCommandRunner;
  final String ffmpegExecutable;
  final String metaflacExecutable;
  final int maxCoverInputBytes;
  final Duration transcodeTimeout;
  final Duration metadataTimeout;
  final ConcurrencyGate _gate;

  /// Transcodes a WAV file to FLAC level 8 atomically via a sibling temp file.
  Future<void> transcodeWavToFlac(File wavFile, File flacFile) async {
    await _rejectSymlinkAsync(wavFile.path);
    await _rejectSymlinkAsync(flacFile.path);
    final inputSpec = _formatFfmpegInput(wavFile);
    await flacFile.parent.create(recursive: true);
    await applyContainerPermissionsAsync(
      flacFile.parent.path,
      isDirectory: true,
    );

    final temporaryFile = _siblingTempFile(flacFile, '.flac');
    final outputPath = _validatedAbsolutePath(temporaryFile);
    try {
      await _gate.run(() async {
        final result = await _runCommand(ffmpegExecutable, <String>[
          '-nostdin',
          '-protocol_whitelist',
          'file',
          '-f',
          'wav',
          '-i',
          inputSpec,
          '-c:a',
          'flac',
          '-compression_level',
          '8',
          '-y',
          outputPath,
        ], timeout: transcodeTimeout);
        if (result.exitCode != 0) {
          throw UpstreamError(
            'ffmpeg WAV-to-FLAC transcode failed (exit ${result.exitCode}): '
            '${_stderrSummary(result)}',
          );
        }
      });
      await _atomicReplace(temporaryFile, flacFile);
    } catch (_) {
      await _deleteQuietly(temporaryFile);
      rethrow;
    }
  }

  /// Writes tags according to container format:
  /// - `.flac`: `metaflac --remove-all-tags --set-tag=... -- <file>`
  /// - `.mp3`: atomic temp-file `ffmpeg` copy with `-id3v2_version 3`
  /// - `.m4a` / `.ogg` / `.opus`: atomic temp-file `ffmpeg` copy
  Future<void> tagAudioFile(File audioFile, AudioTrackMetadata metadata) async {
    await _rejectSymlinkAsync(audioFile.path);
    final extension = path.extension(audioFile.path).toLowerCase();
    if (extension == '.flac') {
      final temporaryFile = _siblingTempFile(audioFile, '.flac');
      final audioPath = _validatedAbsolutePath(temporaryFile);
      final arguments = <String>['--remove-all-tags'];
      _addMetaflacTag(arguments, 'TITLE', metadata.title);
      _addMetaflacTag(arguments, 'ARTIST', metadata.artist);
      _addMetaflacTag(arguments, 'ALBUM', metadata.album);
      _addMetaflacTag(arguments, 'ALBUMARTIST', metadata.albumArtist);
      if (metadata.trackNumber != null) {
        arguments.add('--set-tag=TRACKNUMBER=${metadata.trackNumber}');
      }
      arguments
        ..add('--')
        ..add(audioPath);

      try {
        await audioFile.copy(temporaryFile.path);
        await _gate.run(() async {
          final result = await _runCommand(
            metaflacExecutable,
            arguments,
            timeout: metadataTimeout,
          );
          if (result.exitCode != 0) {
            throw UpstreamError(
              'metaflac tagging failed (exit ${result.exitCode}): '
              '${_stderrSummary(result)}',
            );
          }
        });
        await _atomicReplace(temporaryFile, audioFile);
      } catch (_) {
        await _deleteQuietly(temporaryFile);
        rethrow;
      }
      return;
    }

    if (extension != '.mp3' &&
        extension != '.m4a' &&
        extension != '.ogg' &&
        extension != '.opus') {
      throw UnsupportedMediaTypeError(
        'Unsupported audio tagging format: $extension',
      );
    }

    final inputSpec = _formatFfmpegInput(audioFile);
    final temporaryFile = _siblingTempFile(audioFile, extension);
    final outputPath = _validatedAbsolutePath(temporaryFile);
    final arguments = <String>[
      '-nostdin',
      '-protocol_whitelist',
      'file',
      '-i',
      inputSpec,
      '-map',
      '0',
      '-c',
      'copy',
      '-map_metadata',
      '0',
      if (extension == '.mp3') ...<String>['-id3v2_version', '3'],
      ..._ffmpegMetadataFlags(metadata),
      '-y',
      outputPath,
    ];

    try {
      await _gate.run(() async {
        final result = await _runCommand(
          ffmpegExecutable,
          arguments,
          timeout: metadataTimeout,
        );
        if (result.exitCode != 0) {
          throw UpstreamError(
            'ffmpeg tagging failed (exit ${result.exitCode}): '
            '${_stderrSummary(result)}',
          );
        }
      });
      await _atomicReplace(temporaryFile, audioFile);
    } catch (_) {
      await _deleteQuietly(temporaryFile);
      rethrow;
    }
  }

  /// Re-encodes a single cover image frame into baseline RGB JPEG (`folder.jpg`)
  /// atomically, rejecting non-raster payloads and inputs larger than
  /// [maxCoverInputBytes] (25 MiB) before invoking `ffmpeg`.
  Future<void> sanitizeCoverToJpeg(
    File sourceFile,
    File targetFolderJpg,
  ) async {
    await _rejectSymlinkAsync(sourceFile.path);
    await _rejectSymlinkAsync(targetFolderJpg.path);
    final inputSpec = _formatFfmpegInput(sourceFile);
    final stat = await sourceFile.stat();
    if (stat.type != FileSystemEntityType.file) {
      throw const NotFoundError('Cover source file does not exist.');
    }
    if (stat.size > maxCoverInputBytes) {
      throw ValidationError(
        'Cover image exceeds maximum size of $maxCoverInputBytes bytes.',
      );
    }
    final header = await _readMagicHeader(sourceFile);
    final detected = detectRasterImage(header);
    if (detected == null) {
      throw const UnsupportedMediaTypeError(
        'Cover source file is not a supported raster image.',
      );
    }
    await targetFolderJpg.parent.create(recursive: true);
    await applyContainerPermissionsAsync(
      targetFolderJpg.parent.path,
      isDirectory: true,
    );

    final temporaryFile = _siblingTempFile(targetFolderJpg, '.jpg');
    final outputPath = _validatedAbsolutePath(temporaryFile);
    try {
      await _gate.run(() async {
        final result = await _runCommand(ffmpegExecutable, <String>[
          '-nostdin',
          '-protocol_whitelist',
          'file',
          if (detected.extension == '.jpg' ||
              detected.extension == '.png') ...<String>[
            '-f',
            'image2',
            '-pattern_type',
            'none',
          ],
          '-i',
          inputSpec,
          '-frames:v',
          '1',
          '-pix_fmt',
          'yuvj420p',
          '-f',
          'mjpeg',
          '-y',
          outputPath,
        ], timeout: metadataTimeout);
        if (result.exitCode != 0) {
          throw UpstreamError(
            'ffmpeg cover sanitization failed (exit ${result.exitCode}): '
            '${_stderrSummary(result)}',
          );
        }
      });
      await _atomicReplace(temporaryFile, targetFolderJpg);
    } catch (_) {
      await _deleteQuietly(temporaryFile);
      rethrow;
    }
  }

  Future<ProcessResult> _runCommand(
    String executable,
    List<String> arguments, {
    required Duration timeout,
  }) async {
    final customRunner = _customCommandRunner;
    if (customRunner != null) {
      return customRunner(executable, arguments);
    }
    return _runProcessWithTimeout(executable, arguments, timeout: timeout);
  }

  static Future<ProcessResult> _runProcessWithTimeout(
    String executable,
    List<String> arguments, {
    required Duration timeout,
  }) async {
    final process = await Process.start(executable, arguments);
    final stdoutBuffer = BytesBuilder(copy: false);
    final stderrBuffer = BytesBuilder(copy: false);
    final stdoutFuture = _drainCapped(process.stdout, stdoutBuffer);
    final stderrFuture = _drainCapped(process.stderr, stderrBuffer);
    final int exitCode;
    try {
      exitCode = await process.exitCode.timeout(timeout);
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode.timeout(
        const Duration(seconds: 3),
        onTimeout: () => -1,
      );
      await Future.wait<void>(<Future<void>>[
        stdoutFuture
            .timeout(const Duration(seconds: 3), onTimeout: () {})
            .catchError((Object _) {}),
        stderrFuture
            .timeout(const Duration(seconds: 3), onTimeout: () {})
            .catchError((Object _) {}),
      ]);
      throw UpstreamError(
        '$executable timed out after ${timeout.inSeconds} seconds.',
      );
    }
    await Future.wait<void>(<Future<void>>[stdoutFuture, stderrFuture]);
    return ProcessResult(
      process.pid,
      exitCode,
      utf8.decode(stdoutBuffer.takeBytes(), allowMalformed: true),
      utf8.decode(stderrBuffer.takeBytes(), allowMalformed: true),
    );
  }

  static Future<void> _drainCapped(
    Stream<List<int>> stream,
    BytesBuilder buffer,
  ) async {
    await for (final chunk in stream) {
      final remaining = _maxCapturedOutputBytes - buffer.length;
      if (remaining <= 0) {
        continue;
      }
      if (chunk.length <= remaining) {
        buffer.add(chunk);
      } else {
        buffer.add(chunk.sublist(0, remaining));
      }
    }
  }

  static Future<List<int>> _readMagicHeader(File file) async {
    final bytes = <int>[];
    await for (final chunk in file.openRead(0, 16)) {
      bytes.addAll(chunk);
      if (bytes.length >= 16) {
        break;
      }
    }
    return bytes;
  }

  static String _validatedAbsolutePath(File file) {
    final absolutePath = file.absolute.path;
    if (absolutePath.contains('\x00')) {
      throw const ValidationError('File path contains a NUL byte.');
    }
    return absolutePath;
  }

  static String _formatFfmpegInput(File file) =>
      'file:${_validatedAbsolutePath(file)}';

  static String _sanitizeTagValue(String raw) =>
      raw.replaceAll(_unsafeTagChars, '');

  static void _addMetaflacTag(
    List<String> arguments,
    String key,
    String? value,
  ) {
    if (value == null) {
      return;
    }
    final sanitized = _sanitizeTagValue(value);
    if (sanitized.isNotEmpty) {
      arguments.add('--set-tag=$key=$sanitized');
    }
  }

  static List<String> _ffmpegMetadataFlags(AudioTrackMetadata metadata) {
    final flags = <String>[];
    void add(String key, String? value) {
      if (value == null) {
        return;
      }
      final sanitized = _sanitizeTagValue(value);
      if (sanitized.isNotEmpty) {
        flags
          ..add('-metadata')
          ..add('$key=$sanitized');
      }
    }

    add('title', metadata.title);
    add('artist', metadata.artist);
    add('album', metadata.album);
    add('album_artist', metadata.albumArtist);
    if (metadata.trackNumber != null) {
      add('track', '${metadata.trackNumber}');
    }
    return flags;
  }

  static Future<void> _rejectSymlinkAsync(String entityPath) async {
    if (entityPath.contains('\x00')) {
      throw const ValidationError('File path contains a NUL byte.');
    }
    if (await FileSystemEntity.type(entityPath, followLinks: false) ==
        FileSystemEntityType.link) {
      throw const ForbiddenError('Refusing to process symlink path.');
    }
  }

  static File _siblingTempFile(File target, String extension) {
    final token = List<int>.generate(
      8,
      (_) => _random.nextInt(256),
    ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
    final stem = path.basenameWithoutExtension(target.path);
    return File(path.join(target.parent.path, '.$stem.$token.tmp$extension'));
  }

  static Future<void> _atomicReplace(
    File temporaryFile,
    File destination,
  ) async {
    await applyContainerPermissionsAsync(temporaryFile.path);
    if (Platform.isWindows && await destination.exists()) {
      await destination.delete();
    }
    await temporaryFile.rename(destination.path);
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } on FileSystemException {
      // Best-effort cleanup of staging temp file.
    }
  }

  static String _stderrSummary(ProcessResult result) {
    final text = '${result.stderr}'.trim();
    return text.isEmpty ? 'no error output' : text;
  }
}
