import 'package:meta/meta.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'uniseerr_models.dart';

/// Persisted metadata extension repository record.
@immutable
final class MetadataExtensionRepoRecord {
  const MetadataExtensionRepoRecord({
    required this.id,
    required this.name,
    required this.url,
    required this.enabled,
    this.lastSyncedAt,
    this.lastError,
    this.entryCount = 0,
    required this.createdAt,
    required this.updatedAt,
  });

  factory MetadataExtensionRepoRecord.fromRow(Row row, {int entryCount = 0}) {
    final rawLastSynced = row['last_synced_at'] as String?;
    return MetadataExtensionRepoRecord(
      id: row['id'] as String,
      name: row['name'] as String,
      url: row['url'] as String,
      enabled: (row['enabled'] as int) != 0,
      lastSyncedAt: rawLastSynced != null
          ? DateTime.parse(rawLastSynced).toUtc()
          : null,
      lastError: row['last_error'] as String?,
      entryCount: entryCount,
      createdAt: DateTime.parse(row['created_at'] as String).toUtc(),
      updatedAt: DateTime.parse(row['updated_at'] as String).toUtc(),
    );
  }

  final String id;
  final String name;
  final String url;
  final bool enabled;
  final DateTime? lastSyncedAt;
  final String? lastError;
  final int entryCount;
  final DateTime createdAt;
  final DateTime updatedAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'name': name,
    'url': url,
    'enabled': enabled,
    if (lastSyncedAt != null)
      'lastSyncedAt': lastSyncedAt!.toUtc().toIso8601String(),
    if (lastError != null) 'lastError': lastError,
    'entryCount': entryCount,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };
}

/// Validated catalog entry staged for single-transaction repository sync.
@immutable
final class MetadataRepoEntryRecord {
  MetadataRepoEntryRecord({
    required this.repoId,
    required this.extensionId,
    required this.name,
    required this.version,
    this.description = '',
    required this.scriptUrl,
    required this.sha256,
    required this.contentRating,
    List<String> languages = const <String>[],
    List<String> media = const <String>[],
    List<String> hosts = const <String>[],
    List<String> covers = const <String>[],
    Map<String, Object?> manifest = const <String, Object?>{},
    required this.updatedAt,
  }) : languages = List<String>.unmodifiable(languages),
       media = List<String>.unmodifiable(media),
       hosts = List<String>.unmodifiable(hosts),
       covers = List<String>.unmodifiable(covers),
       manifest = Map<String, Object?>.unmodifiable(manifest);

  factory MetadataRepoEntryRecord.fromRow(Row row) {
    return MetadataRepoEntryRecord(
      repoId: row['repo_id'] as String,
      extensionId: row['extension_id'] as String,
      name: row['name'] as String,
      version: row['version'] as String,
      description: row['description'] as String,
      scriptUrl: row['script_url'] as String,
      sha256: row['sha256'] as String,
      contentRating: row['content_rating'] as String,
      languages: decodeMetadataStringList(row['languages_json'] as String),
      media: decodeMetadataStringList(row['media_json'] as String),
      hosts: decodeMetadataStringList(row['hosts_json'] as String),
      covers: decodeMetadataStringList(row['covers_json'] as String),
      manifest: decodeJsonMap(row['manifest_json'] as String),
      updatedAt: DateTime.parse(row['updated_at'] as String).toUtc(),
    );
  }

  final String repoId;
  final String extensionId;
  final String name;
  final String version;
  final String description;
  final String scriptUrl;
  final String sha256;
  final String contentRating;
  final List<String> languages;
  final List<String> media;
  final List<String> hosts;
  final List<String> covers;
  final Map<String, Object?> manifest;
  final DateTime updatedAt;
}

/// Persisted installed metadata extension record (built-in or third-party).
///
/// [settings] may contain raw secret values and must NEVER be serialized
/// directly into API responses.
@immutable
final class MetadataExtensionRecord {
  MetadataExtensionRecord({
    required this.id,
    required this.name,
    required this.version,
    this.description = '',
    Map<String, Object?> manifest = const <String, Object?>{},
    this.sourceRepoId,
    this.sourceUrl,
    this.scriptPath,
    required this.expectedSha256,
    this.approvedSha256,
    this.trustedAt,
    required this.isBuiltin,
    required this.enabled,
    required this.showInDiscover,
    this.useProxy,
    Map<String, Object?> settings = const <String, Object?>{},
    required this.contentRating,
    List<String> languages = const <String>[],
    List<String> media = const <String>[],
    List<String> hosts = const <String>[],
    List<String> covers = const <String>[],
    this.lastError,
    required this.installedAt,
    required this.updatedAt,
  }) : manifest = Map<String, Object?>.unmodifiable(manifest),
       settings = Map<String, Object?>.unmodifiable(settings),
       languages = List<String>.unmodifiable(languages),
       media = List<String>.unmodifiable(media),
       hosts = List<String>.unmodifiable(hosts),
       covers = List<String>.unmodifiable(covers);

  factory MetadataExtensionRecord.fromRow(Row row) {
    final rawTrustedAt = row['trusted_at'] as String?;
    final rawUseProxy = row['use_proxy'] as int?;
    return MetadataExtensionRecord(
      id: row['id'] as String,
      name: row['name'] as String,
      version: row['version'] as String,
      description: row['description'] as String,
      manifest: decodeJsonMap(row['manifest_json'] as String),
      sourceRepoId: row['source_repo_id'] as String?,
      sourceUrl: row['source_url'] as String?,
      scriptPath: row['script_path'] as String?,
      expectedSha256: row['expected_sha256'] as String,
      approvedSha256: row['approved_sha256'] as String?,
      trustedAt: rawTrustedAt != null
          ? DateTime.parse(rawTrustedAt).toUtc()
          : null,
      isBuiltin: (row['is_builtin'] as int) != 0,
      enabled: (row['enabled'] as int) != 0,
      showInDiscover: (row['show_in_discover'] as int) != 0,
      useProxy: rawUseProxy == null ? null : rawUseProxy != 0,
      settings: decodeJsonMap(row['settings_json'] as String),
      contentRating: row['content_rating'] as String,
      languages: decodeMetadataStringList(row['languages_json'] as String),
      media: decodeMetadataStringList(row['media_json'] as String),
      hosts: decodeMetadataStringList(row['hosts_json'] as String),
      covers: decodeMetadataStringList(row['covers_json'] as String),
      lastError: row['last_error'] as String?,
      installedAt: DateTime.parse(row['installed_at'] as String).toUtc(),
      updatedAt: DateTime.parse(row['updated_at'] as String).toUtc(),
    );
  }

  final String id;
  final String name;
  final String version;
  final String description;
  final Map<String, Object?> manifest;
  final String? sourceRepoId;
  final String? sourceUrl;
  final String? scriptPath;
  final String expectedSha256;
  final String? approvedSha256;
  final DateTime? trustedAt;
  final bool isBuiltin;
  final bool enabled;
  final bool showInDiscover;
  final bool? useProxy;
  final Map<String, Object?> settings;
  final String contentRating;
  final List<String> languages;
  final List<String> media;
  final List<String> hosts;
  final List<String> covers;
  final String? lastError;
  final DateTime installedAt;
  final DateTime updatedAt;

  /// Whether [approvedSha256] is present and matches [expectedSha256] in
  /// constant time.
  bool get isApproved =>
      approvedSha256 != null &&
      approvedSha256!.isNotEmpty &&
      expectedSha256.isNotEmpty &&
      constantTimeEqualsString(approvedSha256!, expectedSha256);

  /// Wire lifecycle status for API serialization.
  String get status {
    if (!isApproved) {
      return 'pending_approval';
    }
    return enabled ? 'approved' : 'disabled';
  }
}

/// Decodes a JSON array column containing string entries.
List<String> decodeMetadataStringList(String rawJson) {
  final decoded = decodeJsonList(rawJson);
  return decoded.whereType<String>().toList(growable: false);
}
