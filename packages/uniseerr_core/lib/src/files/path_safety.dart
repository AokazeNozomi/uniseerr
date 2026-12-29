import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as path;

import '../errors/domain_errors.dart';
import '../security/url_policy.dart';

export 'atomic_fs.dart';

const ForbiddenError _uniformForbiddenPathError = ForbiddenError(
  'Access to path is forbidden.',
);

final RegExp _naturalNamePattern = RegExp(r'(\d+|\D+)');
final RegExp _forbiddenSegmentCharacters = RegExp(r'[<>:"/\\|?*\x00-\x1f\x7f]');
final RegExp _whitespaceRun = RegExp(r'\s+');
final RegExp _windowsDrivePrefix = RegExp(r'^[A-Za-z]:');
final RegExp _safeExtensionPattern = RegExp(
  r'^[A-Za-z0-9][A-Za-z0-9_-]{0,15}$',
);

/// Sanitizes a single directory or path segment for cross-platform safety.
///
/// Strips control characters, path separators (`/` and `\`), and Windows
/// reserved characters (`<>:"|?*`), collapses whitespace, rejects `.` and `..`,
/// and truncates cleanly on a UTF-8 byte boundary to at most [maxBytes].
String sanitizePathSegment(
  String raw, {
  int maxBytes = 120,
  String fallback = 'item',
}) {
  if (maxBytes <= 0) {
    throw ArgumentError.value(maxBytes, 'maxBytes', 'Must be > 0.');
  }
  var cleaned = raw.replaceAll(_forbiddenSegmentCharacters, ' ');
  cleaned = cleaned.replaceAll('..', ' ');
  cleaned = cleaned.replaceAll(_whitespaceRun, ' ');
  cleaned = _trimSpacesAndDots(cleaned);
  if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') {
    return fallback;
  }
  final truncated = _truncateUtf8(cleaned, maxBytes);
  final result = _trimSpacesAndDots(truncated);
  if (result.isEmpty || result == '.' || result == '..') {
    return fallback;
  }
  return result;
}

/// Sanitizes a filename while preserving a safe trailing extension when present.
String sanitizeFilename(
  String raw, {
  int maxBytes = 160,
  String fallback = 'file',
}) {
  if (maxBytes <= 0) {
    throw ArgumentError.value(maxBytes, 'maxBytes', 'Must be > 0.');
  }
  final preCleaned = _trimSpacesAndDots(
    raw
        .replaceAll(_forbiddenSegmentCharacters, ' ')
        .replaceAll(_whitespaceRun, ' '),
  );
  if (preCleaned.isEmpty || preCleaned == '.' || preCleaned == '..') {
    return fallback;
  }

  final dotIndex = preCleaned.lastIndexOf('.');
  if (dotIndex > 0 && dotIndex < preCleaned.length - 1) {
    final rawStem = preCleaned.substring(0, dotIndex);
    final rawExtension = preCleaned.substring(dotIndex + 1);
    if (_safeExtensionPattern.hasMatch(rawExtension)) {
      final extensionSuffix = '.$rawExtension';
      final extensionBytes = utf8.encode(extensionSuffix).length;
      if (extensionBytes < maxBytes) {
        final stemBudget = maxBytes - extensionBytes;
        final safeStem = sanitizePathSegment(
          rawStem,
          maxBytes: stemBudget,
          fallback: fallback,
        );
        final candidate = '$safeStem$extensionSuffix';
        if (utf8.encode(candidate).length <= maxBytes) {
          return candidate;
        }
      }
    }
  }

  return sanitizePathSegment(
    preCleaned,
    maxBytes: maxBytes,
    fallback: fallback,
  );
}

List<String> _parseSafeRelativeSegments(String relativePath) {
  if (relativePath.contains('\x00')) {
    throw _uniformForbiddenPathError;
  }
  final normalizedInput = relativePath.replaceAll(r'\', '/').trim();
  if (normalizedInput.isEmpty ||
      normalizedInput.startsWith('/') ||
      _windowsDrivePrefix.hasMatch(normalizedInput) ||
      path.isAbsolute(relativePath)) {
    throw _uniformForbiddenPathError;
  }

  final safeSegments = <String>[];
  for (final segment in normalizedInput.split('/')) {
    if (segment.isEmpty || segment == '.') {
      continue;
    }
    if (segment == '..') {
      throw _uniformForbiddenPathError;
    }
    safeSegments.add(segment);
  }
  return safeSegments;
}

/// Resolves [relativePath] strictly within [root], rejecting null bytes,
/// absolute paths, drive prefixes, `..` traversal, and symlink escapes.
///
/// Always throws [ForbiddenError] uniformly so callers never leak filesystem
/// existence details.
String resolvePathWithinRoot(Directory root, String relativePath) {
  final safeSegments = _parseSafeRelativeSegments(relativePath);
  final canonicalRoot = _canonicalizeExistingRootSync(root);
  final candidate = safeSegments.isEmpty
      ? canonicalRoot
      : path.normalize(path.joinAll(<String>[canonicalRoot, ...safeSegments]));

  if (!_isWithinRoot(canonicalRoot, candidate)) {
    throw _uniformForbiddenPathError;
  }

  // Walk every prefix component to catch symlinks (including dangling ones)
  // that escape the canonical root directory.
  var current = canonicalRoot;
  for (final segment in safeSegments) {
    current = path.join(current, segment);
    final entityType = FileSystemEntity.typeSync(current, followLinks: false);
    if (entityType == FileSystemEntityType.link) {
      final resolvedTarget = _resolveSymlinkOrThrowSync(current);
      if (!_isWithinRoot(canonicalRoot, resolvedTarget)) {
        throw _uniformForbiddenPathError;
      }
      current = resolvedTarget;
    } else if (entityType == FileSystemEntityType.notFound) {
      break;
    }
  }

  if (FileSystemEntity.typeSync(candidate, followLinks: false) !=
      FileSystemEntityType.notFound) {
    final resolvedCandidate = _resolveSymlinkOrThrowSync(candidate);
    if (!_isWithinRoot(canonicalRoot, resolvedCandidate)) {
      throw _uniformForbiddenPathError;
    }
    return resolvedCandidate;
  }

  return candidate;
}

/// Asynchronously resolves [relativePath] strictly within [root], rejecting
/// null bytes, absolute paths, drive prefixes, `..` traversal, and symlink
/// escapes without blocking the event loop.
///
/// Always throws [ForbiddenError] uniformly so callers never leak filesystem
/// existence details.
Future<String> resolvePathWithinRootAsync(
  Directory root,
  String relativePath,
) async {
  final safeSegments = _parseSafeRelativeSegments(relativePath);
  final canonicalRoot = await _canonicalizeExistingRootAsync(root);
  final candidate = safeSegments.isEmpty
      ? canonicalRoot
      : path.normalize(path.joinAll(<String>[canonicalRoot, ...safeSegments]));

  if (!_isWithinRoot(canonicalRoot, candidate)) {
    throw _uniformForbiddenPathError;
  }

  var current = canonicalRoot;
  for (final segment in safeSegments) {
    current = path.join(current, segment);
    final entityType = await FileSystemEntity.type(current, followLinks: false);
    if (entityType == FileSystemEntityType.link) {
      final resolvedTarget = await _resolveSymlinkOrThrowAsync(current);
      if (!_isWithinRoot(canonicalRoot, resolvedTarget)) {
        throw _uniformForbiddenPathError;
      }
      current = resolvedTarget;
    } else if (entityType == FileSystemEntityType.notFound) {
      break;
    }
  }

  if (await FileSystemEntity.type(candidate, followLinks: false) !=
      FileSystemEntityType.notFound) {
    final resolvedCandidate = await _resolveSymlinkOrThrowAsync(candidate);
    if (!_isWithinRoot(canonicalRoot, resolvedCandidate)) {
      throw _uniformForbiddenPathError;
    }
    return resolvedCandidate;
  }

  return candidate;
}

String _canonicalizeExistingRootSync(Directory root) {
  final normalized = path.normalize(root.absolute.path);
  try {
    return path.normalize(root.resolveSymbolicLinksSync());
  } on FileSystemException {
    return normalized;
  }
}

Future<String> _canonicalizeExistingRootAsync(Directory root) async {
  final normalized = path.normalize(root.absolute.path);
  try {
    return path.normalize(await root.resolveSymbolicLinks());
  } on FileSystemException {
    return normalized;
  }
}

String _resolveSymlinkOrThrowSync(String entityPath) {
  try {
    return path.normalize(File(entityPath).resolveSymbolicLinksSync());
  } on FileSystemException {
    throw _uniformForbiddenPathError;
  }
}

Future<String> _resolveSymlinkOrThrowAsync(String entityPath) async {
  try {
    return path.normalize(await File(entityPath).resolveSymbolicLinks());
  } on FileSystemException {
    throw _uniformForbiddenPathError;
  }
}

bool _isWithinRoot(String canonicalRoot, String candidate) {
  final normalizedRoot = _normalizeForComparison(canonicalRoot);
  final normalizedCandidate = _normalizeForComparison(candidate);
  if (normalizedCandidate == normalizedRoot) {
    return true;
  }
  final separator = path.separator;
  final prefix = normalizedRoot.endsWith(separator)
      ? normalizedRoot
      : '$normalizedRoot$separator';
  return normalizedCandidate.startsWith(prefix);
}

String _normalizeForComparison(String rawPath) {
  final normalized = path.normalize(rawPath);
  return Platform.isWindows ? normalized.toLowerCase() : normalized;
}

String _trimSpacesAndDots(String value) {
  var start = 0;
  var end = value.length;
  while (start < end) {
    final codeUnit = value.codeUnitAt(start);
    if (codeUnit == 0x20 || codeUnit == 0x2E) {
      start += 1;
    } else {
      break;
    }
  }
  while (end > start) {
    final codeUnit = value.codeUnitAt(end - 1);
    if (codeUnit == 0x20 || codeUnit == 0x2E) {
      end -= 1;
    } else {
      break;
    }
  }
  return value.substring(start, end);
}

String _truncateUtf8(String value, int maxBytes) {
  final buffer = StringBuffer();
  var usedBytes = 0;
  for (final rune in value.runes) {
    final character = String.fromCharCode(rune);
    final byteLength = utf8.encode(character).length;
    if (usedBytes + byteLength > maxBytes) {
      break;
    }
    buffer.write(character);
    usedBytes += byteLength;
  }
  return buffer.toString();
}

/// Validates a relative path inside an archive or staged tree.
///
/// Rejects empty paths, null bytes, control characters, backslashes, leading
/// `/`, Windows drive prefixes, `..` traversal segments, `.` segments, and
/// empty interior segments.
String validateStrictRelativePath(
  String rawPath, {
  bool allowTrailingSlash = false,
}) {
  if (rawPath.isEmpty || containsControlCharacters(rawPath)) {
    throw ForbiddenError('Invalid relative path: "$rawPath".');
  }
  if (rawPath.contains(r'\')) {
    throw ForbiddenError('Backslashes are forbidden in path: "$rawPath".');
  }
  if (rawPath.startsWith('/') || _windowsDrivePrefix.hasMatch(rawPath)) {
    throw ForbiddenError('Absolute paths are forbidden: "$rawPath".');
  }

  var candidate = rawPath;
  if (allowTrailingSlash && candidate.endsWith('/')) {
    candidate = candidate.substring(0, candidate.length - 1);
    if (candidate.isEmpty) {
      throw ForbiddenError('Invalid empty relative path: "$rawPath".');
    }
  }

  final segments = candidate.split('/');
  for (final segment in segments) {
    if (segment.isEmpty || segment == '.' || segment == '..') {
      throw ForbiddenError('Unsafe path segment in: "$rawPath".');
    }
  }
  return candidate;
}

/// Validates a single filename with no directory separators or traversal.
String validateStrictFilename(String rawFilename) {
  final validated = validateStrictRelativePath(rawFilename);
  if (validated.contains('/')) {
    throw ForbiddenError(
      'Filename must not contain separators: "$rawFilename".',
    );
  }
  return validated;
}

/// Returns whether a POSIX [stMode] identifies a symbolic link.
bool isUnixSymlinkMode(int stMode) => (stMode & 0xF000) == 0xA000;

/// Returns whether a POSIX [stMode] identifies a non-regular special file.
bool isUnsupportedUnixFileMode(int stMode) {
  final fileType = stMode & 0xF000;
  return fileType != 0 && fileType != 0x8000 && fileType != 0x4000;
}

/// Compares path or title segments in natural numeric order (e.g. `2` before
/// `10`).
int compareNaturalNames(String left, String right) {
  final leftMatches = _naturalNamePattern
      .allMatches(left.toLowerCase())
      .map((match) => match.group(0)!)
      .toList(growable: false);
  final rightMatches = _naturalNamePattern
      .allMatches(right.toLowerCase())
      .map((match) => match.group(0)!)
      .toList(growable: false);
  final limit = min(leftMatches.length, rightMatches.length);
  for (var index = 0; index < limit; index++) {
    final leftPart = leftMatches[index];
    final rightPart = rightMatches[index];
    if (leftPart == rightPart) {
      continue;
    }
    final leftNumber = BigInt.tryParse(leftPart);
    final rightNumber = BigInt.tryParse(rightPart);
    if (leftNumber != null && rightNumber != null) {
      final compared = leftNumber.compareTo(rightNumber);
      if (compared != 0) {
        return compared;
      }
    }
    return leftPart.compareTo(rightPart);
  }
  return leftMatches.length.compareTo(rightMatches.length);
}
