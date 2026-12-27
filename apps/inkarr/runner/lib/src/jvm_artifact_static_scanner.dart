import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:meta/meta.dart';
import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Finding emitted by [JvmArtifactStaticScanner] when a forbidden JVM/DEX API
/// reference is detected inside an archive entry.
@immutable
final class JvmStaticScanFinding {
  const JvmStaticScanFinding({required this.entryPath, required this.token});

  final String entryPath;
  final String token;

  @override
  String toString() => 'Forbidden API "$token" in "$entryPath"';
}

/// Static deny-list scanner inspecting `.class` and `.dex` entries inside JVM
/// JAR/APK archives before staging or opening.
final class JvmArtifactStaticScanner {
  const JvmArtifactStaticScanner({
    this.maxEntries = defaultMaxEntries,
    this.maxUncompressedBytes = defaultMaxUncompressedBytes,
  });

  static const int defaultMaxEntries = 4096;
  static const int defaultMaxUncompressedBytes = 128 * 1024 * 1024;

  static const List<String> forbiddenApiTokens = <String>[
    'java/lang/ProcessBuilder',
    'java/lang/Runtime',
    'java/nio/file/',
    'java/net/Socket',
    'java/net/ServerSocket',
    'java/net/URLClassLoader',
    'dalvik/system/DexClassLoader',
    'dalvik/system/PathClassLoader',
    'dalvik/system/InMemoryDexClassLoader',
    'javax/script/ScriptEngine',
    'java/lang/reflect/Method',
    'java/lang/System;->load',
    'loadLibrary',
  ];

  static final RegExp _forbiddenExecPattern = RegExp(
    r'(?<![A-Za-z0-9_])exec(?![A-Za-z0-9_])',
  );

  final int maxEntries;
  final int maxUncompressedBytes;

  /// Scans all `.class`, `.dex`, and nested `.jar` entries of a JAR/APK ZIP
  /// archive while enforcing a cumulative entry and byte budget across nested
  /// archives.
  List<JvmStaticScanFinding> scanZipBytes(Uint8List bytes, {int depth = 0}) {
    final budget = _ScanBudget(
      remainingEntries: maxEntries,
      remainingBytes: maxUncompressedBytes,
    );
    return _scanZipBytesWithBudget(bytes, depth: depth, budget: budget);
  }

  List<JvmStaticScanFinding> _scanZipBytesWithBudget(
    Uint8List bytes, {
    required int depth,
    required _ScanBudget budget,
  }) {
    if (depth > 3) {
      throw const ValidationError(
        'JVM artifact nested JAR recursion exceeded maximum depth.',
      );
    }
    if (budget.remainingEntries <= 0) {
      throw ValidationError(
        'JVM artifact exceeds maximum entry count ($maxEntries).',
      );
    }
    if (budget.remainingBytes <= 0) {
      throw ValidationError(
        'JVM artifact decompressed content exceeds allowed byte quota.',
      );
    }
    preflightZipCentralDirectory(
      bytes,
      maxEntries: budget.remainingEntries,
      maxUncompressedBytes: budget.remainingBytes,
      label: 'JVM artifact',
    );

    final findings = <JvmStaticScanFinding>[];

    try {
      final archive = ZipDecoder().decodeStream(
        InputMemoryStream(bytes),
        verify: true,
      );
      for (final entry in archive.files) {
        if (entry.isSymbolicLink ||
            entry.isHardLink ||
            isUnixSymlinkMode(entry.mode)) {
          throw ForbiddenError(
            'Blocked link entry in JVM artifact archive: ${entry.name}',
          );
        }
        final unixMode = entry.mode;
        if (unixMode != 0 && isUnsupportedUnixFileMode(unixMode)) {
          throw ForbiddenError(
            'Blocked non-regular entry in JVM artifact archive: ${entry.name}',
          );
        }
        budget.remainingEntries -= 1;
        if (budget.remainingEntries < 0) {
          throw ValidationError(
            'JVM artifact exceeds maximum entry count ($maxEntries).',
          );
        }
        final normalizedPath = validateStrictRelativePath(
          entry.name,
          allowTrailingSlash: true,
        );
        if (entry.isDirectory || entry.name.endsWith('/')) {
          continue;
        }
        final lowerPath = normalizedPath.toLowerCase();
        if (!lowerPath.endsWith('.class') &&
            !lowerPath.endsWith('.dex') &&
            !lowerPath.endsWith('.jar')) {
          continue;
        }

        final output = BoundedMemoryOutputStream(
          remainingBytes: budget.remainingBytes,
          label: 'JVM artifact',
        );
        entry.writeContent(output);
        final entryBytes = output.takeBytes();
        budget.remainingBytes -= entryBytes.length;

        if (lowerPath.endsWith('.jar')) {
          findings.addAll(
            _scanZipBytesWithBudget(
              entryBytes,
              depth: depth + 1,
              budget: budget,
            ),
          );
          continue;
        }

        final content = String.fromCharCodes(entryBytes);
        for (final token in forbiddenApiTokens) {
          if (content.contains(token)) {
            findings.add(
              JvmStaticScanFinding(entryPath: normalizedPath, token: token),
            );
          }
        }
        if (_forbiddenExecPattern.hasMatch(content)) {
          findings.add(
            JvmStaticScanFinding(entryPath: normalizedPath, token: 'exec'),
          );
        }
      }
    } on ArchiveException catch (error) {
      throw ValidationError(
        'Invalid JVM artifact ZIP archive: ${error.message}',
      );
    }

    return List<JvmStaticScanFinding>.unmodifiable(findings);
  }

  /// Scans [bytes] in a worker isolate so large archives never block the event loop.
  Future<List<JvmStaticScanFinding>> scanZipBytesAsync(Uint8List bytes) {
    final maxEntries = this.maxEntries;
    final maxUncompressedBytes = this.maxUncompressedBytes;
    return Isolate.run(
      () => JvmArtifactStaticScanner(
        maxEntries: maxEntries,
        maxUncompressedBytes: maxUncompressedBytes,
      ).scanZipBytes(bytes),
    );
  }

  /// Preflights and scans [bytes], throwing [ForbiddenError] if any forbidden
  /// JVM/DEX API token is detected.
  void assertSafe(Uint8List bytes) {
    final findings = scanZipBytes(bytes);
    if (findings.isNotEmpty) {
      final first = findings.first;
      throw ForbiddenError(
        'JVM artifact blocked by static deny-list: ${first.token} in ${first.entryPath}.',
      );
    }
  }

  /// Asynchronous variant of [assertSafe] executing scanning in a worker isolate.
  Future<void> assertSafeAsync(Uint8List bytes) async {
    final findings = await scanZipBytesAsync(bytes);
    if (findings.isNotEmpty) {
      final first = findings.first;
      throw ForbiddenError(
        'JVM artifact blocked by static deny-list: ${first.token} in ${first.entryPath}.',
      );
    }
  }
}

final class _ScanBudget {
  _ScanBudget({required this.remainingEntries, required this.remainingBytes});

  int remainingEntries;
  int remainingBytes;
}
