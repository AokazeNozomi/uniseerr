import 'dart:convert';
import 'dart:typed_data';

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
/// Delegates central-directory preflight (including encrypted-entry, symlink,
/// non-regular mode, traversal, duplicate-path, and quota checks) and bounded
/// extraction to `uniseerr_core`.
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

    final extracted = extractZipEntriesBounded(
      bytes,
      maxEntries: maxEntries,
      maxUncompressedBytes: maxUncompressedBytes,
      label: '.px',
    );

    final manifestText = _decodeOptionalUtf8(extracted, manifestEntryPath);
    if (manifestText == null) {
      throw const ValidationError(
        'Extension package is missing required Payload/source.json.',
      );
    }
    final scriptText = _decodeOptionalUtf8(extracted, scriptEntryPath);
    if (scriptText == null || scriptText.trim().isEmpty) {
      throw const ValidationError(
        'Extension package is missing required non-empty Payload/main.js.',
      );
    }

    final manifestJson = _decodeJsonObject(manifestText, manifestEntryPath);
    final manifest = PxManifest.fromJson(manifestJson);

    final settingsJson = _decodeOptionalUtf8(extracted, settingsEntryPath);
    if (settingsJson != null) {
      _validateJsonDocument(settingsJson, settingsEntryPath);
    }
    final filtersJson = _decodeOptionalUtf8(extracted, filtersEntryPath);
    if (filtersJson != null) {
      _validateJsonDocument(filtersJson, filtersEntryPath);
    }

    return PxPackage(
      manifest: manifest,
      script: scriptText,
      settingsSchemaJson: settingsJson,
      filtersJson: filtersJson,
    );
  }

  String? _decodeOptionalUtf8(
    Map<String, Uint8List> extracted,
    String entryPath,
  ) {
    final entryBytes = extracted[entryPath];
    if (entryBytes == null) {
      return null;
    }
    try {
      return utf8.decode(entryBytes);
    } on FormatException {
      throw ValidationError('Entry "$entryPath" must be valid UTF-8 text.');
    }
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
