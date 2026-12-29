import 'dart:convert';
import 'dart:typed_data';

import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/phonarr_models.dart';
import '../storage/phonarr_database.dart';

const int _maxManifestBytes = 1024 * 1024;
const int maxRepositoryNameLength = 120;
const String _manifestEntryPath = 'Payload/source.json';
final RegExp sha256HexPattern = RegExp(r'^[0-9a-f]{64}$');
final RegExp _safeIdPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,79}$');

/// Extracts an optional repository display name from a raw `index.json` body.
///
/// Inspects `name`, `repositoryName`, `title`, and `repository.name` in order,
/// returning the first trimmed non-empty string within [maxRepositoryNameLength]
/// characters and free of control characters, or `null` otherwise.
String? extractRepositoryName(String rawBody) {
  final Object? decoded;
  try {
    decoded = jsonDecode(rawBody);
  } on FormatException {
    return null;
  }
  if (decoded is! Map) {
    return null;
  }
  final nestedRepository = decoded['repository'];
  final candidates = <Object?>[
    decoded['name'],
    decoded['repositoryName'],
    decoded['title'],
    nestedRepository is Map ? nestedRepository['name'] : null,
  ];
  for (final candidate in candidates) {
    if (candidate is! String) {
      continue;
    }
    final trimmed = candidate.trim();
    if (trimmed.isNotEmpty &&
        trimmed.length <= maxRepositoryNameLength &&
        !containsControlCharacters(trimmed)) {
      return trimmed;
    }
  }
  return null;
}

/// Parses and validates every entry in a repository `index.json` payload up
/// front so callers commit atomically or abort with zero partial DB mutations.
List<DiscoveredExtensionEntry> parseRepositoryEntries(
  String rawBody, {
  required Uri baseUri,
  required bool httpsOnly,
}) {
  final Object? decoded;
  try {
    decoded = jsonDecode(rawBody);
  } on FormatException {
    throw const UpstreamError('Extension repository returned invalid JSON.');
  }
  final List<Object?> rawEntries;
  if (decoded is Map && decoded['extensions'] is List) {
    rawEntries = decoded['extensions'] as List<Object?>;
  } else if (decoded is List) {
    rawEntries = decoded;
  } else {
    throw const UpstreamError(
      'Extension repository index must contain an "extensions" array.',
    );
  }

  final entries = <DiscoveredExtensionEntry>[];
  final seenIds = <String>{};
  for (final rawEntry in rawEntries) {
    if (rawEntry is! Map) {
      continue;
    }
    final entry = <String, Object?>{
      for (final item in rawEntry.entries)
        if (item.key is String) item.key as String: item.value,
    };
    final id = entry['id'];
    final name = entry['name'];
    final version = entry['version'];
    final downloadUrl = entry['downloadUrl'] ?? entry['download_url'];
    final sha = entry['sha256'];
    if (id is! String ||
        name is! String ||
        version is! String ||
        downloadUrl is! String ||
        sha is! String) {
      continue;
    }
    validateExtensionIdentifier(id, 'extension id');
    if (!seenIds.add(id)) {
      throw ValidationError(
        'Extension repository index contains duplicate extension id "$id".',
      );
    }
    final trimmedName = name.trim();
    final trimmedVersion = version.trim();
    if (trimmedName.isEmpty) {
      throw ValidationError('Extension "$id" declares an empty name.');
    }
    if (trimmedVersion.isEmpty) {
      throw ValidationError('Extension "$id" declares an empty version.');
    }
    final normalizedSha = sha.trim().toLowerCase();
    if (!sha256HexPattern.hasMatch(normalizedSha)) {
      throw ValidationError(
        'Extension "$id" declares an invalid SHA-256 digest.',
      );
    }
    final resolvedDownloadUrl = resolveAndValidateExtensionDownloadUrl(
      baseUri: baseUri,
      rawDownloadUrl: downloadUrl,
      extensionId: id,
      httpsOnly: httpsOnly,
    );
    final allowedHosts = validateAllowedHostsList(
      entry['allowedHosts'] ?? entry['allowed_hosts'],
      fieldLabel: 'Extension "$id" allowedHosts',
    );
    final rawProxyPolicy =
        entry['jpProxyPolicy'] ?? entry['jp_proxy_policy'] ?? 'never';
    if (rawProxyPolicy is! String) {
      throw ValidationError(
        'Extension "$id" declares an invalid jpProxyPolicy.',
      );
    }
    final JpProxyPolicy jpProxyPolicy;
    try {
      jpProxyPolicy = JpProxyPolicy.fromWireValue(rawProxyPolicy);
    } on FormatException catch (error) {
      throw ValidationError(
        'Extension "$id" declares an invalid jpProxyPolicy: ${error.message}',
      );
    }
    final rawContentRating = entry['contentRating'] ?? entry['content_rating'];
    final String contentRating;
    if (rawContentRating == null) {
      contentRating = 'unknown';
    } else if (rawContentRating is String &&
        rawContentRating.trim().isNotEmpty) {
      contentRating = rawContentRating.trim();
    } else {
      throw ValidationError(
        'Extension "$id" declares an invalid contentRating.',
      );
    }
    final rawCapabilities = entry['capabilities'];
    final capabilities = rawCapabilities is List
        ? rawCapabilities.whereType<String>().toList(growable: false)
        : const <String>[];

    entries.add(
      DiscoveredExtensionEntry(
        id: id,
        name: trimmedName,
        version: trimmedVersion,
        downloadUrl: resolvedDownloadUrl.toString(),
        sha256: normalizedSha,
        allowedHosts: allowedHosts,
        jpProxyPolicy: jpProxyPolicy,
        contentRating: contentRating,
        capabilities: capabilities,
      ),
    );
  }
  return entries;
}

/// Validates that the embedded `Payload/source.json` inside [archiveBytes]
/// matches the repository TrustGate record [extension].
void verifyPxManifestMatches(
  InstalledExtension extension,
  Uint8List archiveBytes, {
  required int maxPxEntries,
  required int maxPxUncompressedBytes,
}) {
  final manifestJson = _readPxManifestJson(
    archiveBytes,
    maxPxEntries: maxPxEntries,
    maxPxUncompressedBytes: maxPxUncompressedBytes,
  );
  final manifestId = manifestJson['id'];
  if (manifestId is! String || manifestId.trim() != extension.id) {
    throw ConflictError(
      'Extension "${extension.id}" package source.json id does not match repository record.',
    );
  }
  _requireNonBlankManifestField(manifestJson, 'name');
  _requireNonBlankManifestField(manifestJson, 'version');
  final manifestRating = _requireNonBlankManifestField(
    manifestJson,
    'contentRating',
  );
  if (manifestRating != extension.contentRating.trim()) {
    throw ConflictError(
      'Extension "${extension.id}" package source.json contentRating does not match repository record.',
    );
  }
  final manifestHosts = validateAllowedHostsList(
    manifestJson['allowedHosts'],
    fieldLabel: 'Package source.json allowedHosts',
  );
  final expectedHosts = canonicalizeAllowedHosts(extension.allowedHosts);
  if (!sameStringList(manifestHosts, expectedHosts)) {
    throw ConflictError(
      'Extension "${extension.id}" package source.json allowedHosts do not match repository record.',
    );
  }
  final rawProxyPolicy = manifestJson['jpProxyPolicy'];
  final JpProxyPolicy manifestProxyPolicy;
  if (rawProxyPolicy == null) {
    manifestProxyPolicy = JpProxyPolicy.never;
  } else if (rawProxyPolicy is String) {
    try {
      manifestProxyPolicy = JpProxyPolicy.fromWireValue(rawProxyPolicy);
    } on FormatException catch (error) {
      throw ValidationError(
        'Package source.json has invalid jpProxyPolicy: ${error.message}',
      );
    }
  } else {
    throw const ValidationError(
      'Package source.json field "jpProxyPolicy" must be a string.',
    );
  }
  if (manifestProxyPolicy != extension.jpProxyPolicy) {
    throw ConflictError(
      'Extension "${extension.id}" package source.json jpProxyPolicy does not match repository record.',
    );
  }
}

/// Validates a repository or extension identifier.
void validateExtensionIdentifier(String value, String label) {
  if (!_safeIdPattern.hasMatch(value) || value.contains('..')) {
    throw ValidationError('Invalid $label "$value".');
  }
}

/// Validates a non-empty list of outbound host allowlist patterns.
List<String> validateAllowedHostsList(
  Object? raw, {
  required String fieldLabel,
}) {
  if (raw is! List || raw.isEmpty) {
    throw ValidationError('$fieldLabel must be a non-empty list of strings.');
  }
  final entries = <String>[];
  for (final item in raw) {
    if (item is! String) {
      throw ValidationError('$fieldLabel must contain only strings.');
    }
    entries.add(item);
  }
  return canonicalizeAllowedHosts(normalizeAllowedHosts(entries));
}

/// Resolves and validates an extension download URL against [baseUri] and
/// public HTTP(S) egress policy.
Uri resolveAndValidateExtensionDownloadUrl({
  required Uri baseUri,
  required String rawDownloadUrl,
  required String extensionId,
  required bool httpsOnly,
}) {
  if (rawDownloadUrl.isEmpty ||
      containsControlCharacters(rawDownloadUrl) ||
      rawDownloadUrl.contains(r'\')) {
    throw ValidationError(
      'Extension "$extensionId" declares a disallowed downloadUrl.',
    );
  }
  final trimmed = rawDownloadUrl.trim();
  if (trimmed.isEmpty) {
    throw ValidationError(
      'Extension "$extensionId" declares a disallowed downloadUrl.',
    );
  }
  final Uri resolved;
  try {
    resolved = baseUri.resolve(trimmed);
  } on FormatException {
    throw ValidationError(
      'Extension "$extensionId" declares a malformed downloadUrl.',
    );
  }
  final validated = validateStrictPublicHttpUrl(
    resolved.toString(),
    httpsOnly: httpsOnly,
  );
  if (validated == null) {
    throw ValidationError(
      'Extension "$extensionId" declares a disallowed downloadUrl.',
    );
  }
  return validated;
}

/// Returns `true` when [left] and [right] contain identical strings in order.
bool sameStringList(List<String> left, List<String> right) {
  if (left.length != right.length) {
    return false;
  }
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) {
      return false;
    }
  }
  return true;
}

String _requireNonBlankManifestField(
  Map<String, Object?> manifestJson,
  String key,
) {
  final value = manifestJson[key];
  if (value is! String || value.trim().isEmpty) {
    throw ValidationError(
      'Package source.json field "$key" must be a non-empty string.',
    );
  }
  return value.trim();
}

Map<String, Object?> _readPxManifestJson(
  Uint8List archiveBytes, {
  required int maxPxEntries,
  required int maxPxUncompressedBytes,
}) {
  if (archiveBytes.isEmpty) {
    throw const ValidationError('Extension package is empty.');
  }
  if (archiveBytes.length > maxPxUncompressedBytes) {
    throw ValidationError(
      'Extension package exceeds maximum size of $maxPxUncompressedBytes bytes.',
    );
  }
  final entries = extractZipEntriesBounded(
    archiveBytes,
    maxEntries: maxPxEntries,
    maxUncompressedBytes: maxPxUncompressedBytes,
    label: '.px',
  );
  final manifestBytes = entries[_manifestEntryPath];
  if (manifestBytes == null) {
    throw const ValidationError(
      'Extension package is missing required Payload/source.json.',
    );
  }
  if (manifestBytes.length > _maxManifestBytes) {
    throw ValidationError(
      'Entry "$_manifestEntryPath" exceeds maximum allowed size of '
      '$_maxManifestBytes bytes.',
    );
  }
  final String manifestText;
  try {
    manifestText = utf8.decode(manifestBytes);
  } on FormatException {
    throw const ValidationError(
      'Entry "Payload/source.json" must be valid UTF-8 text.',
    );
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(manifestText);
  } on FormatException {
    throw const ValidationError(
      'Entry "Payload/source.json" is not valid JSON.',
    );
  }
  if (decoded is! Map) {
    throw const ValidationError(
      'Entry "Payload/source.json" must be a JSON object.',
    );
  }
  final result = <String, Object?>{};
  for (final item in decoded.entries) {
    if (item.key is! String) {
      throw const ValidationError(
        'Entry "Payload/source.json" must contain only string keys.',
      );
    }
    result[item.key as String] = item.value;
  }
  return result;
}
