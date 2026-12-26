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
  /// archive and returns any forbidden API findings found.
  List<JvmStaticScanFinding> scanZipBytes(Uint8List bytes, {int depth = 0}) {
    if (depth > 3) {
      throw const ValidationError(
        'JVM artifact nested JAR recursion exceeded maximum depth.',
      );
    }
    preflightZipCentralDirectory(
      bytes,
      maxEntries: maxEntries,
      maxUncompressedBytes: maxUncompressedBytes,
      label: 'JVM artifact',
    );

    final findings = <JvmStaticScanFinding>[];
    var remainingBytes = maxUncompressedBytes;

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

        final output = _BoundedMemoryOutputStream(
          remainingBytes: remainingBytes,
          errorMessage:
              'JVM artifact decompressed content exceeds allowed byte quota.',
        );
        entry.writeContent(output);
        final entryBytes = output.takeBytes();
        remainingBytes -= entryBytes.length;

        if (lowerPath.endsWith('.jar')) {
          findings.addAll(scanZipBytes(entryBytes, depth: depth + 1));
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

final class _BoundedMemoryOutputStream extends OutputStream {
  _BoundedMemoryOutputStream({
    required this.remainingBytes,
    required this.errorMessage,
  }) : super(byteOrder: ByteOrder.littleEndian);

  final int remainingBytes;
  final String errorMessage;
  final BytesBuilder _buffer = BytesBuilder(copy: false);
  int _bytesWritten = 0;

  void _reserve(int count) {
    if (count < 0 || count > remainingBytes - _bytesWritten) {
      throw ValidationError(errorMessage);
    }
    _bytesWritten += count;
  }

  Uint8List takeBytes() => _buffer.takeBytes();

  @override
  int get length => _bytesWritten;

  @override
  void clear() {
    _buffer.clear();
    _bytesWritten = 0;
  }

  @override
  void flush() {}

  @override
  void writeByte(int value) {
    _reserve(1);
    _buffer.addByte(value);
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    final count = length ?? bytes.length;
    _reserve(count);
    if (count == bytes.length) {
      _buffer.add(bytes);
    } else {
      _buffer.add(bytes.sublist(0, count));
    }
  }

  @override
  void writeRange(Uint8List bytes, int start, int end) {
    final count = end - start;
    _reserve(count);
    _buffer.add(Uint8List.sublistView(bytes, start, end));
  }

  @override
  void writeStream(InputStream stream) {
    _reserve(stream.length);
    _buffer.add(stream.toUint8List());
  }

  @override
  Uint8List subset(int start, [int? end]) {
    final snapshot = _buffer.toBytes();
    return Uint8List.sublistView(snapshot, start, end);
  }
}
