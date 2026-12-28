import 'dart:convert';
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
  static const String systemLoadFindingToken = 'java/lang/System.load';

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
        final callsSystemLoad = lowerPath.endsWith('.class')
            ? _classReferencesSystemLoad(entryBytes)
            : _dexReferencesSystemLoad(entryBytes);
        if (callsSystemLoad) {
          findings.add(
            JvmStaticScanFinding(
              entryPath: normalizedPath,
              token: systemLoadFindingToken,
            ),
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

  /// Preflights and scans [bytes] in a worker isolate, throwing
  /// [ForbiddenError] if any forbidden JVM/DEX API reference is detected.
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

bool _classReferencesSystemLoad(Uint8List bytes) {
  if (bytes.length < 10) {
    return false;
  }
  final view = ByteData.sublistView(bytes);
  if (view.getUint32(0, Endian.big) != 0xCAFEBABE) {
    return false;
  }
  final constantPoolCount = view.getUint16(8, Endian.big);
  if (constantPoolCount < 1) {
    return false;
  }

  final utf8ByIndex = <int, String>{};
  final classNameIndexByIndex = <int, int>{};
  final nameAndTypeByIndex = <int, (int nameIndex, int descriptorIndex)>{};
  final methodRefs = <(int classIndex, int nameAndTypeIndex)>[];

  var offset = 10;
  var index = 1;
  while (index < constantPoolCount) {
    if (offset >= bytes.length) {
      return false;
    }
    final tag = bytes[offset++];
    switch (tag) {
      case 1: // CONSTANT_Utf8
        if (offset + 2 > bytes.length) {
          return false;
        }
        final length = view.getUint16(offset, Endian.big);
        offset += 2;
        if (offset + length > bytes.length) {
          return false;
        }
        utf8ByIndex[index] = utf8.decode(
          Uint8List.sublistView(bytes, offset, offset + length),
          allowMalformed: true,
        );
        offset += length;
      case 3 || 4: // Integer, Float
        offset += 4;
      case 5 || 6: // Long, Double (occupies two CP entries)
        offset += 8;
        index += 1;
      case 7: // CONSTANT_Class
        if (offset + 2 > bytes.length) {
          return false;
        }
        classNameIndexByIndex[index] = view.getUint16(offset, Endian.big);
        offset += 2;
      case 8 || 16 || 19 || 20: // String, MethodType, Module, Package
        offset += 2;
      case 9: // Fieldref
        offset += 4;
      case 10 || 11: // Methodref, InterfaceMethodref
        if (offset + 4 > bytes.length) {
          return false;
        }
        methodRefs.add((
          view.getUint16(offset, Endian.big),
          view.getUint16(offset + 2, Endian.big),
        ));
        offset += 4;
      case 12: // CONSTANT_NameAndType
        if (offset + 4 > bytes.length) {
          return false;
        }
        nameAndTypeByIndex[index] = (
          view.getUint16(offset, Endian.big),
          view.getUint16(offset + 2, Endian.big),
        );
        offset += 4;
      case 15: // MethodHandle
        offset += 3;
      case 17 || 18: // Dynamic, InvokeDynamic
        offset += 4;
      default:
        return false;
    }
    if (offset > bytes.length) {
      return false;
    }
    index += 1;
  }

  for (final (classIndex, nameAndTypeIndex) in methodRefs) {
    final classNameIndex = classNameIndexByIndex[classIndex];
    final nameAndType = nameAndTypeByIndex[nameAndTypeIndex];
    if (classNameIndex == null || nameAndType == null) {
      continue;
    }
    final className = utf8ByIndex[classNameIndex];
    final methodName = utf8ByIndex[nameAndType.$1];
    if (className == 'java/lang/System' && methodName == 'load') {
      return true;
    }
  }
  return false;
}

const int _dexMaxScannedStringBytes = 19;
const List<int> _dexSystemClassDescriptorBytes = <int>[
  0x4C, 0x6A, 0x61, 0x76, 0x61, 0x2F, // Ljava/
  0x6C, 0x61, 0x6E, 0x67, 0x2F, // lang/
  0x53, 0x79, 0x73, 0x74, 0x65, 0x6D, 0x3B, // System;
];
const List<int> _dexLoadMethodNameBytes = <int>[0x6C, 0x6F, 0x61, 0x64]; // load

bool _dexReferencesSystemLoad(Uint8List bytes) {
  if (bytes.length < 112) {
    return false;
  }
  if (bytes[0] != 0x64 ||
      bytes[1] != 0x65 ||
      bytes[2] != 0x78 ||
      bytes[3] != 0x0A ||
      bytes[7] != 0x00) {
    return false;
  }
  final view = ByteData.sublistView(bytes);
  final stringIdsSize = view.getUint32(56, Endian.little);
  final stringIdsOff = view.getUint32(60, Endian.little);
  final typeIdsSize = view.getUint32(64, Endian.little);
  final typeIdsOff = view.getUint32(68, Endian.little);
  final methodIdsSize = view.getUint32(88, Endian.little);
  final methodIdsOff = view.getUint32(92, Endian.little);

  if (stringIdsSize == 0 || typeIdsSize == 0 || methodIdsSize == 0) {
    return false;
  }
  if (!_tableFits(bytes.length, stringIdsOff, stringIdsSize, 4) ||
      !_tableFits(bytes.length, typeIdsOff, typeIdsSize, 4) ||
      !_tableFits(bytes.length, methodIdsOff, methodIdsSize, 8)) {
    return false;
  }

  final systemStringIds = <int>{};
  final loadStringIds = <int>{};
  for (var stringIndex = 0; stringIndex < stringIdsSize; stringIndex++) {
    final dataOffset = view.getUint32(
      stringIdsOff + stringIndex * 4,
      Endian.little,
    );
    var cursor = dataOffset;
    if (cursor >= bytes.length) {
      continue;
    }
    // Skip ULEB128 UTF-16 code unit length prefix.
    var shift = 0;
    var lengthTerminated = false;
    while (cursor < bytes.length && shift < 35) {
      final byte = bytes[cursor++];
      if ((byte & 0x80) == 0) {
        lengthTerminated = true;
        break;
      }
      shift += 7;
    }
    if (!lengthTerminated || cursor >= bytes.length) {
      continue;
    }
    if (_matchesNullTerminatedBytes(
      bytes,
      cursor,
      _dexSystemClassDescriptorBytes,
    )) {
      systemStringIds.add(stringIndex);
    } else if (_matchesNullTerminatedBytes(
      bytes,
      cursor,
      _dexLoadMethodNameBytes,
    )) {
      loadStringIds.add(stringIndex);
    }
  }
  if (systemStringIds.isEmpty || loadStringIds.isEmpty) {
    return false;
  }

  for (var i = 0; i < methodIdsSize; i++) {
    final entryOffset = methodIdsOff + i * 8;
    final classIndex = view.getUint16(entryOffset, Endian.little);
    final nameIndex = view.getUint32(entryOffset + 4, Endian.little);
    if (classIndex >= typeIdsSize) {
      continue;
    }
    final descriptorIndex = view.getUint32(
      typeIdsOff + classIndex * 4,
      Endian.little,
    );
    if (systemStringIds.contains(descriptorIndex) &&
        loadStringIds.contains(nameIndex)) {
      return true;
    }
  }
  return false;
}

bool _matchesNullTerminatedBytes(
  Uint8List bytes,
  int start,
  List<int> expected,
) {
  final expectedLength = expected.length;
  if (expectedLength >= _dexMaxScannedStringBytes ||
      start + expectedLength >= bytes.length ||
      bytes[start + expectedLength] != 0) {
    return false;
  }
  for (var index = 0; index < expectedLength; index++) {
    if (bytes[start + index] != expected[index]) {
      return false;
    }
  }
  return true;
}

bool _tableFits(int totalLength, int offset, int count, int itemSize) {
  if (offset < 0 || count < 0 || offset > totalLength) {
    return false;
  }
  final maxItems = (totalLength - offset) ~/ itemSize;
  return count <= maxItems;
}

final class _ScanBudget {
  _ScanBudget({required this.remainingEntries, required this.remainingBytes});

  int remainingEntries;
  int remainingBytes;
}
