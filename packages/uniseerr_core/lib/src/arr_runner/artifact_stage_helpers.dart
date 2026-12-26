import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../errors/domain_errors.dart';
import 'host_policy.dart';

final RegExp _sha256HexPattern = RegExp(r'^[0-9a-fA-F]{64}$');

/// Validates and lowercases an expected 64-character SHA-256 hex digest.
String validateExpectedSha256Hex(String rawExpectedSha256) {
  final normalized = rawExpectedSha256.trim().toLowerCase();
  if (!_sha256HexPattern.hasMatch(normalized)) {
    throw const ValidationError(
      'expectedSha256 must be a 64-character hexadecimal SHA-256 digest.',
    );
  }
  return normalized;
}

/// Decodes base64 artifact bytes while enforcing a strict [maxArtifactBytes]
/// upper bound before and after decoding.
Uint8List decodeBoundedBase64Artifact(
  String rawBase64, {
  required int maxArtifactBytes,
}) {
  final compact = rawBase64.trim();
  if (compact.isEmpty) {
    throw const ValidationError('Artifact base64Bytes must not be empty.');
  }
  final maxBase64Length = ((maxArtifactBytes + 2) ~/ 3) * 4 + 16;
  if (compact.length > maxBase64Length) {
    throw ValidationError(
      'Artifact exceeds maximum allowed size of $maxArtifactBytes bytes.',
    );
  }
  final Uint8List decoded;
  try {
    decoded = base64Decode(compact);
  } on FormatException {
    throw const ValidationError('Artifact base64Bytes is not valid base64.');
  }
  if (decoded.isEmpty) {
    throw const ValidationError('Artifact payload is empty.');
  }
  if (decoded.length > maxArtifactBytes) {
    throw ValidationError(
      'Artifact exceeds maximum allowed size of $maxArtifactBytes bytes.',
    );
  }
  return decoded;
}

/// Derives a safe staged identifier capped at 128 characters.
String deriveStagedArtifactId(
  String ecosystem,
  String artifactId,
  String sha256HexDigest,
) {
  final digestPrefix = sha256HexDigest.substring(0, 12);
  final maxPrefixLength = 128 - digestPrefix.length - 1;
  final rawPrefix = '${ecosystem}_$artifactId';
  final safePrefix = rawPrefix.length <= maxPrefixLength
      ? rawPrefix
      : rawPrefix.substring(0, maxPrefixLength);
  return validateSafeIdentifier(
    '${safePrefix}_$digestPrefix',
    fieldName: 'stagedId',
  );
}

/// Removes stale entries inside [directory] without following symlinks.
Future<int> purgeStageDirectory(Directory directory) async {
  if (!await directory.exists()) {
    return 0;
  }
  var removed = 0;
  await for (final entity in directory.list(
    recursive: false,
    followLinks: false,
  )) {
    try {
      await entity.delete(recursive: true);
      removed += 1;
    } on FileSystemException {
      // Best-effort startup cleanup.
    }
  }
  return removed;
}
