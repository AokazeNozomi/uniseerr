import 'package:meta/meta.dart';

import '../errors/domain_errors.dart';

/// Extraction safety limits applied before and during archive extraction.
@immutable
final class ArchiveQuotas {
  const ArchiveQuotas({
    this.maxFiles = 5000,
    this.maxUncompressedBytes = 8 * 1024 * 1024 * 1024,
    this.listTimeout = const Duration(seconds: 120),
    this.extractTimeout = const Duration(seconds: 600),
  });

  final int maxFiles;
  final int maxUncompressedBytes;
  final Duration listTimeout;
  final Duration extractTimeout;
}

/// Metadata parsed during archive preflight inspection.
@immutable
final class ArchivePreflightEntry {
  const ArchivePreflightEntry({
    required this.path,
    required this.sizeBytes,
    required this.isDirectory,
    required this.isSymlink,
    required this.isHardlink,
  });

  final String path;
  final int sizeBytes;
  final bool isDirectory;
  final bool isSymlink;
  final bool isHardlink;
}

final RegExp _windowsDrivePrefix = RegExp(r'^[A-Za-z]:');
final RegExp _digitsOnly = RegExp(r'^\d+$');
final RegExp _sevenZipKeyPattern = RegExp(r'^[A-Za-z][A-Za-z0-9 _/-]*$');
final RegExp _bsdtarLinePattern = RegExp(
  r'^([\-dlhcbps])([rwxstST\-]{9})[+@]?\s+\d+\s+\S+\s+\S+\s+(\d+)\s+\S+\s+\S+\s+\S+\s+(.+)$',
);

const Set<String> _blockedSevenZipModePrefixes = <String>{
  'b',
  'c',
  'p',
  's',
  'h',
  'l',
};

/// Validates an archive entry path before extraction.
///
/// Rejects empty paths, null bytes, control characters, Windows drive
/// prefixes, leading `/` or `\`, `..` traversal segments, and empty interior
/// segments. Returns the normalized forward-slash relative path.
String validateArchiveEntryPath(String rawPath) {
  if (rawPath.isEmpty) {
    throw const ForbiddenError('Archive entry path is empty.');
  }
  for (var index = 0; index < rawPath.length; index++) {
    final codeUnit = rawPath.codeUnitAt(index);
    if (codeUnit == 0) {
      throw const ForbiddenError('Archive entry contains a null byte.');
    }
    if (codeUnit < 0x20 || codeUnit == 0x7F) {
      throw const ForbiddenError('Archive entry contains a control character.');
    }
  }

  var normalized = rawPath.replaceAll(r'\', '/');
  if (normalized.startsWith('/') || _windowsDrivePrefix.hasMatch(normalized)) {
    throw ForbiddenError('Blocked absolute archive path: $rawPath');
  }

  if (normalized.endsWith('/')) {
    normalized = normalized.substring(0, normalized.length - 1);
    if (normalized.isEmpty) {
      throw const ForbiddenError('Archive entry path is empty.');
    }
  }

  final segments = normalized.split('/');
  final safeSegments = <String>[];
  for (final segment in segments) {
    if (segment.isEmpty) {
      throw ForbiddenError('Blocked archive path with empty segment: $rawPath');
    }
    if (segment == '..') {
      throw ForbiddenError('Blocked archive path traversal: $rawPath');
    }
    if (segment == '.') {
      continue;
    }
    safeSegments.add(segment);
  }

  if (safeSegments.isEmpty) {
    throw const ForbiddenError('Archive entry path resolves to empty.');
  }
  return safeSegments.join('/');
}

/// Strictly parses `7zz l -slt` output and enforces path, link, mode, folder,
/// and quota invariants.
List<ArchivePreflightEntry> parseSevenZipSltListing(
  String output, {
  ArchiveQuotas quotas = const ArchiveQuotas(),
}) {
  final lines = output.replaceAll('\r\n', '\n').split('\n');
  final separatorIndex = lines.indexOf('----------');
  if (separatorIndex < 0) {
    throw const UpstreamError(
      '7-Zip archive listing is missing the expected entry separator.',
    );
  }

  final entries = <ArchivePreflightEntry>[];
  final currentBlock = <String>[];
  var fileCount = 0;
  var totalBytes = 0;

  void flushBlock() {
    if (currentBlock.isEmpty) {
      return;
    }
    final fields = _parseSevenZipBlock(currentBlock);
    currentBlock.clear();

    final entryPath = fields['Path']!;
    final attributes = fields['Attributes'] ?? '';
    final mode = fields['Mode'] ?? '';
    final modePrefix = mode.isNotEmpty ? mode[0] : '';
    final hasBlockedModePrefix = _blockedSevenZipModePrefixes.contains(
      modePrefix,
    );
    final isSymlink =
        (fields['Symbolic Link']?.isNotEmpty ?? false) ||
        modePrefix == 'l' ||
        attributes.contains('L') ||
        attributes.contains('l');
    final isHardlink =
        (fields['Hard Link']?.isNotEmpty ?? false) || modePrefix == 'h';

    if (isSymlink || isHardlink) {
      throw ForbiddenError('Blocked link entry in archive: $entryPath');
    }
    if (hasBlockedModePrefix) {
      throw ForbiddenError('Blocked non-regular entry in archive: $entryPath');
    }

    final folder = fields['Folder'];
    if (folder != null && folder != '+' && folder != '-') {
      throw ForbiddenError(
        'Invalid Folder metadata in 7-Zip archive entry: $entryPath',
      );
    }

    final safePath = validateArchiveEntryPath(entryPath);
    final isDirectory = folder == '+';
    if (isDirectory) {
      final rawDirectorySize = fields['Size'];
      if (rawDirectorySize != null && rawDirectorySize.isNotEmpty) {
        if (!_digitsOnly.hasMatch(rawDirectorySize) ||
            (int.tryParse(rawDirectorySize) ?? -1) != 0) {
          throw ForbiddenError(
            'Directory entry declares non-zero Size metadata: $entryPath',
          );
        }
      }
      entries.add(
        ArchivePreflightEntry(
          path: safePath,
          sizeBytes: 0,
          isDirectory: true,
          isSymlink: false,
          isHardlink: false,
        ),
      );
      return;
    }

    final rawSize = fields['Size'];
    if (rawSize == null || !_digitsOnly.hasMatch(rawSize)) {
      throw UpstreamError(
        'Archive entry is missing numeric Size metadata: $entryPath',
      );
    }
    final entrySize = int.tryParse(rawSize);
    if (entrySize == null || entrySize < 0) {
      throw UpstreamError(
        'Archive entry has invalid Size metadata: $entryPath',
      );
    }

    fileCount += 1;
    if (fileCount > quotas.maxFiles) {
      throw UpstreamError(
        'Archive exceeds maximum file count limit (${quotas.maxFiles}).',
        code: 'archive_quota_exceeded',
      );
    }
    if (entrySize > quotas.maxUncompressedBytes - totalBytes) {
      throw const UpstreamError(
        'Archive exceeds cumulative uncompressed size quota.',
        code: 'archive_quota_exceeded',
      );
    }
    totalBytes += entrySize;

    entries.add(
      ArchivePreflightEntry(
        path: safePath,
        sizeBytes: entrySize,
        isDirectory: false,
        isSymlink: false,
        isHardlink: false,
      ),
    );
  }

  for (var index = separatorIndex + 1; index < lines.length; index++) {
    final line = lines[index];
    if (line.isEmpty) {
      flushBlock();
    } else {
      currentBlock.add(line);
    }
  }
  flushBlock();

  return entries;
}

/// Strictly parses `bsdtar -tvf` output and enforces path, link, and quota
/// invariants.
List<ArchivePreflightEntry> parseBsdtarVerboseListing(
  String output, {
  ArchiveQuotas quotas = const ArchiveQuotas(),
}) {
  final entries = <ArchivePreflightEntry>[];
  var fileCount = 0;
  var totalBytes = 0;

  final lines = output.replaceAll('\r\n', '\n').split('\n');
  for (final rawLine in lines) {
    final line = rawLine.trim();
    if (line.isEmpty) {
      continue;
    }
    final match = _bsdtarLinePattern.firstMatch(line);
    if (match == null) {
      throw const ForbiddenError('Malformed bsdtar archive listing line.');
    }

    final entryType = match.group(1)!;
    final rawSize = match.group(3)!;
    final rawEntryPath = match.group(4)!;

    if (entryType == 'l') {
      throw ForbiddenError('Blocked symlink entry in archive: $rawEntryPath');
    }
    if (entryType == 'h') {
      throw ForbiddenError('Blocked hardlink entry in archive: $rawEntryPath');
    }
    if (entryType != '-' && entryType != 'd') {
      throw ForbiddenError(
        'Blocked non-regular entry in archive: $rawEntryPath',
      );
    }
    if (rawEntryPath.contains(' link to ') || rawEntryPath.contains(' -> ')) {
      throw ForbiddenError('Blocked link entry in archive: $rawEntryPath');
    }

    final safePath = validateArchiveEntryPath(rawEntryPath);
    if (entryType == 'd') {
      entries.add(
        ArchivePreflightEntry(
          path: safePath,
          sizeBytes: 0,
          isDirectory: true,
          isSymlink: false,
          isHardlink: false,
        ),
      );
      continue;
    }

    final entrySize = int.tryParse(rawSize);
    if (entrySize == null || entrySize < 0) {
      throw UpstreamError(
        'Archive entry has invalid Size metadata: $rawEntryPath',
      );
    }

    fileCount += 1;
    if (fileCount > quotas.maxFiles) {
      throw UpstreamError(
        'Archive exceeds maximum file count limit (${quotas.maxFiles}).',
        code: 'archive_quota_exceeded',
      );
    }
    if (entrySize > quotas.maxUncompressedBytes - totalBytes) {
      throw const UpstreamError(
        'Archive exceeds cumulative uncompressed size quota.',
        code: 'archive_quota_exceeded',
      );
    }
    totalBytes += entrySize;

    entries.add(
      ArchivePreflightEntry(
        path: safePath,
        sizeBytes: entrySize,
        isDirectory: false,
        isSymlink: false,
        isHardlink: false,
      ),
    );
  }

  return entries;
}

Map<String, String> _parseSevenZipBlock(List<String> blockLines) {
  final fields = <String, String>{};
  for (final line in blockLines) {
    final String rawKey;
    final String value;
    final separatorIndex = line.indexOf(' = ');
    if (separatorIndex >= 0) {
      rawKey = line.substring(0, separatorIndex);
      value = line.substring(separatorIndex + 3);
    } else if (line.endsWith(' =')) {
      rawKey = line.substring(0, line.length - 2);
      value = '';
    } else {
      throw const ForbiddenError('Malformed 7-Zip archive metadata line.');
    }

    final key = rawKey.trim();
    if (!_sevenZipKeyPattern.hasMatch(key)) {
      throw const ForbiddenError('Invalid 7-Zip archive metadata key.');
    }
    if (fields.containsKey(key)) {
      throw ForbiddenError('Duplicate "$key" entry in 7-Zip metadata block.');
    }
    fields[key] = value.trim();
  }

  final entryPath = fields['Path'];
  if (entryPath == null || entryPath.isEmpty) {
    throw const ForbiddenError('7-Zip metadata block is missing a Path field.');
  }
  return fields;
}
