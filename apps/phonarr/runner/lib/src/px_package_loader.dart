import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:meta/meta.dart';
import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'px_manifest.dart';

/// Validated contents extracted from an Aidoku-modeled `.px` extension archive.
@immutable
final class PxPackage {
  const PxPackage({
    required this.manifest,
    required this.script,
    this.settingsSchemaJson,
    this.filtersJson,
  });

  final PxManifest manifest;
  final String script;
  final String? settingsSchemaJson;
  final String? filtersJson;
}

/// Loads and strictly preflights `.px` ZIP extension bundles.
///
/// Scans central directory headers with `files: false` before decoding any
/// entry body, rejecting traversal, leading slashes, backslashes, symlinks,
/// duplicate paths, non-regular entries, > [maxEntries] entries, and
/// > [maxUncompressedBytes] cumulative uncompressed bytes.
final class PxPackageLoader {
  const PxPackageLoader({
    this.maxEntries = defaultMaxEntries,
    this.maxUncompressedBytes = defaultMaxUncompressedBytes,
  });

  static const int defaultMaxEntries = 64;
  static const int defaultMaxUncompressedBytes = 10 * 1024 * 1024;

  static const String manifestEntryPath = 'Payload/source.json';
  static const String scriptEntryPath = 'Payload/main.js';
  static const String settingsEntryPath = 'Payload/settings.json';
  static const String filtersEntryPath = 'Payload/filters.json';

  final int maxEntries;
  final int maxUncompressedBytes;

  /// Preflights and loads a `.px` archive from raw [bytes].
  PxPackage loadBytes(Uint8List bytes) {
    if (bytes.isEmpty) {
      throw const ValidationError('Extension package is empty.');
    }
    if (bytes.length > maxUncompressedBytes) {
      throw ValidationError(
        'Extension package exceeds maximum size of $maxUncompressedBytes bytes.',
      );
    }

    try {
      _preflightCentralDirectory(bytes);
      final contents = _decodeWithByteBudget(bytes);

      final manifestText = contents[manifestEntryPath];
      if (manifestText == null) {
        throw const ValidationError(
          'Extension package is missing required Payload/source.json.',
        );
      }
      final scriptText = contents[scriptEntryPath];
      if (scriptText == null || scriptText.trim().isEmpty) {
        throw const ValidationError(
          'Extension package is missing required non-empty Payload/main.js.',
        );
      }

      final manifestJson = _decodeJsonObject(manifestText, manifestEntryPath);
      final manifest = PxManifest.fromJson(manifestJson);

      final settingsJson = contents[settingsEntryPath];
      if (settingsJson != null) {
        _validateJsonDocument(settingsJson, settingsEntryPath);
      }
      final filtersJson = contents[filtersEntryPath];
      if (filtersJson != null) {
        _validateJsonDocument(filtersJson, filtersEntryPath);
      }

      return PxPackage(
        manifest: manifest,
        script: scriptText,
        settingsSchemaJson: settingsJson,
        filtersJson: filtersJson,
      );
    } on ArchiveException catch (error) {
      throw ValidationError('Invalid .px ZIP archive: ${error.message}');
    }
  }

  void _preflightCentralDirectory(Uint8List bytes) {
    final directory = ZipDirectory();
    final inputStream = InputMemoryStream(bytes);
    final seenPaths = <String>{};
    var entryCount = 0;
    var totalUncompressedBytes = 0;
    var hasManifest = false;
    var hasScript = false;

    for (final header in directory.headers(
      inputStream,
      verify: true,
      files: false,
    )) {
      final rawName = header.filename;
      final unixMode = header.externalFileAttributes >> 16;
      if (isUnixSymlinkMode(unixMode)) {
        throw ForbiddenError('Blocked symlink entry in .px archive: $rawName');
      }
      if (unixMode != 0 && isUnsupportedUnixFileMode(unixMode)) {
        throw ForbiddenError(
          'Blocked non-regular entry in .px archive: $rawName',
        );
      }

      entryCount += 1;
      if (entryCount > maxEntries) {
        throw ValidationError(
          'Extension package exceeds maximum entry count ($maxEntries).',
        );
      }

      final normalizedPath = validateStrictRelativePath(
        rawName,
        allowTrailingSlash: true,
      );
      final duplicateKey = normalizedPath.toLowerCase();
      if (!seenPaths.add(duplicateKey)) {
        throw ValidationError(
          'Duplicate entry path in .px archive: $normalizedPath',
        );
      }

      final isDirectory =
          rawName.endsWith('/') ||
          ((header.versionMadeBy >> 8) == 0 &&
              (header.externalFileAttributes & 0x10) != 0) ||
          (unixMode != 0 && (unixMode & 0xF000) == 0x4000);
      if (isDirectory) {
        continue;
      }

      if (header.uncompressedSize < 0 ||
          header.uncompressedSize >
              maxUncompressedBytes - totalUncompressedBytes) {
        throw ValidationError(
          'Extension package exceeds maximum uncompressed size of $maxUncompressedBytes bytes.',
        );
      }
      totalUncompressedBytes += header.uncompressedSize;

      if (normalizedPath == manifestEntryPath) {
        hasManifest = true;
      } else if (normalizedPath == scriptEntryPath) {
        hasScript = true;
      }
    }

    if (directory.filePosition < 0) {
      throw const ValidationError(
        'Extension package is not a valid ZIP archive.',
      );
    }
    if (!hasManifest) {
      throw const ValidationError(
        'Extension package is missing required Payload/source.json.',
      );
    }
    if (!hasScript) {
      throw const ValidationError(
        'Extension package is missing required Payload/main.js.',
      );
    }
  }

  Map<String, String> _decodeWithByteBudget(Uint8List bytes) {
    final decoder = ZipDecoder();
    final archive = decoder.decodeStream(
      InputMemoryStream(bytes),
      verify: true,
    );
    final extractedText = <String, String>{};
    var remainingBytes = maxUncompressedBytes;

    for (final entry in archive.files) {
      if (entry.isSymbolicLink ||
          entry.isHardLink ||
          isUnixSymlinkMode(entry.mode)) {
        throw ForbiddenError(
          'Blocked link entry in .px archive: ${entry.name}',
        );
      }
      final normalizedPath = validateStrictRelativePath(
        entry.name,
        allowTrailingSlash: true,
      );
      if (entry.isDirectory || entry.name.endsWith('/')) {
        continue;
      }

      final output = _BoundedMemoryOutputStream(remainingBytes: remainingBytes);
      entry.writeContent(output);
      final entryBytes = output.takeBytes();
      remainingBytes -= entryBytes.length;

      if (normalizedPath == manifestEntryPath ||
          normalizedPath == scriptEntryPath ||
          normalizedPath == settingsEntryPath ||
          normalizedPath == filtersEntryPath) {
        try {
          extractedText[normalizedPath] = utf8.decode(entryBytes);
        } on FormatException {
          throw ValidationError(
            'Entry "$normalizedPath" must be valid UTF-8 text.',
          );
        }
      }
    }

    return extractedText;
  }

  Map<String, Object?> _decodeJsonObject(String rawText, String entryPath) {
    final Object? decoded;
    try {
      decoded = jsonDecode(rawText);
    } on FormatException {
      throw ValidationError('Entry "$entryPath" is not valid JSON.');
    }
    try {
      return requireStringKeyMap(decoded, entryPath);
    } on FormatException catch (error) {
      throw ValidationError('Entry "$entryPath" is invalid: ${error.message}');
    }
  }

  void _validateJsonDocument(String rawText, String entryPath) {
    try {
      jsonDecode(rawText);
    } on FormatException {
      throw ValidationError('Entry "$entryPath" is not valid JSON.');
    }
  }
}

final class _BoundedMemoryOutputStream extends OutputStream {
  _BoundedMemoryOutputStream({required this.remainingBytes})
    : super(byteOrder: ByteOrder.littleEndian);

  final int remainingBytes;
  final BytesBuilder _buffer = BytesBuilder(copy: false);
  int _bytesWritten = 0;

  void _reserve(int count) {
    if (count < 0 || count > remainingBytes - _bytesWritten) {
      throw const ValidationError(
        'Extension package decompressed content exceeds allowed byte quota.',
      );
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
