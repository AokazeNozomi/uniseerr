import 'dart:convert';

import 'package:meta/meta.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/media_identity.dart';

/// Authorization roles for UniSeerr accounts.
enum UserRole {
  admin('admin'),
  user('user');

  const UserRole(this.wireValue);

  final String wireValue;

  static UserRole parse(String rawValue) {
    final normalized = rawValue.trim().toLowerCase();
    for (final role in UserRole.values) {
      if (role.wireValue == normalized) {
        return role;
      }
    }
    throw FormatException('Unknown user role "$rawValue".');
  }
}

/// Supported external service integration kinds.
enum ServiceInstanceKind {
  radarr('radarr'),
  sonarr('sonarr'),
  whisparr('whisparr'),
  scryer('scryer'),
  inkarr('inkarr'),
  phonarr('phonarr'),
  jellyfin('jellyfin'),
  komga('komga'),
  shoko('shoko');

  const ServiceInstanceKind(this.wireValue);

  final String wireValue;

  static ServiceInstanceKind parse(String rawValue) {
    final normalized = rawValue.trim().toLowerCase();
    for (final kind in ServiceInstanceKind.values) {
      if (kind.wireValue == normalized) {
        return kind;
      }
    }
    throw FormatException('Unknown service instance kind "$rawValue".');
  }
}

/// Lifecycle states for a UniSeerr media request.
enum RequestStatus {
  pending('pending'),
  approved('approved'),
  submitted('submitted'),
  downloading('downloading'),
  processing('processing'),
  available('available'),
  failed('failed'),
  cancelled('cancelled'),
  denied('denied');

  const RequestStatus(this.wireValue);

  final String wireValue;

  static RequestStatus parse(String rawValue) {
    final normalized = rawValue.trim().toLowerCase();
    for (final status in RequestStatus.values) {
      if (status.wireValue == normalized) {
        return status;
      }
    }
    throw FormatException('Unknown request status "$rawValue".');
  }
}

/// Stored user account record. [passwordHash] is never serialized by [toJson].
@immutable
final class UserRecord {
  const UserRecord({
    required this.id,
    required this.username,
    required this.displayName,
    this.email,
    this.passwordHash,
    required this.role,
    required this.allowAdult,
    this.oidcIssuer,
    this.oidcSubject,
    required this.autoApprove,
    this.quotaLimit,
    required this.quotaWindowDays,
    required this.isActive,
    required this.createdAt,
    required this.updatedAt,
  });

  factory UserRecord.fromRow(Row row) {
    return UserRecord(
      id: row['id'] as int,
      username: row['username'] as String,
      displayName: row['display_name'] as String,
      email: row['email'] as String?,
      passwordHash: row['password_hash'] as String?,
      role: UserRole.parse(row['role'] as String),
      allowAdult: (row['allow_adult'] as int) != 0,
      oidcIssuer: row['oidc_issuer'] as String?,
      oidcSubject: row['oidc_subject'] as String?,
      autoApprove: (row['auto_approve'] as int) != 0,
      quotaLimit: row['quota_limit'] as int?,
      quotaWindowDays: row['quota_window_days'] as int,
      isActive: (row['is_active'] as int) != 0,
      createdAt: DateTime.parse(row['created_at'] as String).toUtc(),
      updatedAt: DateTime.parse(row['updated_at'] as String).toUtc(),
    );
  }

  final int id;
  final String username;
  final String displayName;
  final String? email;
  final String? passwordHash;
  final UserRole role;
  final bool allowAdult;
  final String? oidcIssuer;
  final String? oidcSubject;
  final bool autoApprove;
  final int? quotaLimit;
  final int quotaWindowDays;
  final bool isActive;
  final DateTime createdAt;
  final DateTime updatedAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'username': username,
    'displayName': displayName,
    if (email != null) 'email': email,
    'hasPassword': passwordHash != null && passwordHash!.isNotEmpty,
    'role': role.wireValue,
    'allowAdult': allowAdult,
    if (oidcIssuer != null) 'oidcIssuer': oidcIssuer,
    if (oidcSubject != null) 'oidcSubject': oidcSubject,
    'autoApprove': autoApprove,
    if (quotaLimit != null) 'quotaLimit': quotaLimit,
    'quotaWindowDays': quotaWindowDays,
    'isActive': isActive,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };
}

/// Stored browser session record.
@immutable
final class SessionRecord {
  const SessionRecord({
    required this.tokenHash,
    required this.userId,
    required this.expiresAt,
    required this.createdAt,
  });

  factory SessionRecord.fromRow(Row row) {
    return SessionRecord(
      tokenHash: row['token_hash'] as String,
      userId: row['user_id'] as int,
      expiresAt: DateTime.parse(row['expires_at'] as String).toUtc(),
      createdAt: DateTime.parse(row['created_at'] as String).toUtc(),
    );
  }

  final String tokenHash;
  final int userId;
  final DateTime expiresAt;
  final DateTime createdAt;

  bool isExpired([DateTime? now]) {
    final reference = (now ?? DateTime.now()).toUtc();
    return !expiresAt.toUtc().isAfter(reference);
  }
}

/// Stored user API key metadata. [keyHash] is never serialized by [toJson].
@immutable
final class ApiKeyRecord {
  const ApiKeyRecord({
    required this.id,
    required this.userId,
    required this.name,
    required this.keyPrefix,
    required this.keyHash,
    this.lastUsedAt,
    required this.createdAt,
  });

  factory ApiKeyRecord.fromRow(Row row) {
    final rawLastUsedAt = row['last_used_at'] as String?;
    return ApiKeyRecord(
      id: row['id'] as int,
      userId: row['user_id'] as int,
      name: row['name'] as String,
      keyPrefix: row['key_prefix'] as String,
      keyHash: row['key_hash'] as String,
      lastUsedAt: rawLastUsedAt != null
          ? DateTime.parse(rawLastUsedAt).toUtc()
          : null,
      createdAt: DateTime.parse(row['created_at'] as String).toUtc(),
    );
  }

  final int id;
  final int userId;
  final String name;
  final String keyPrefix;
  final String keyHash;
  final DateTime? lastUsedAt;
  final DateTime createdAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'userId': userId,
    'name': name,
    'keyPrefix': keyPrefix,
    if (lastUsedAt != null) 'lastUsedAt': lastUsedAt!.toUtc().toIso8601String(),
    'createdAt': createdAt.toUtc().toIso8601String(),
  };
}

/// Ephemeral PKCE/OIDC authorization flow state.
@immutable
final class OidcAuthStateRecord {
  const OidcAuthStateRecord({
    required this.stateHash,
    required this.nonce,
    required this.codeVerifier,
    required this.browserBindingHash,
    required this.redirectPath,
    required this.expiresAt,
    required this.createdAt,
  });

  factory OidcAuthStateRecord.fromRow(Row row) {
    return OidcAuthStateRecord(
      stateHash: row['state_hash'] as String,
      nonce: row['nonce'] as String,
      codeVerifier: row['code_verifier'] as String,
      browserBindingHash: row['browser_binding_hash'] as String,
      redirectPath: row['redirect_path'] as String,
      expiresAt: DateTime.parse(row['expires_at'] as String).toUtc(),
      createdAt: DateTime.parse(row['created_at'] as String).toUtc(),
    );
  }

  final String stateHash;
  final String nonce;
  final String codeVerifier;
  final String browserBindingHash;
  final String redirectPath;
  final DateTime expiresAt;
  final DateTime createdAt;

  bool isExpired([DateTime? now]) {
    final reference = (now ?? DateTime.now()).toUtc();
    return !expiresAt.toUtc().isAfter(reference);
  }
}

/// Configured external fulfillment or media server instance.
///
/// [apiKey] and [webhookSecret] are never emitted by [toJson].
@immutable
final class ServiceInstanceRecord {
  ServiceInstanceRecord({
    required this.id,
    required this.kind,
    required this.name,
    required this.baseUrl,
    this.publicUrl,
    this.apiKey,
    this.webhookSecret,
    List<MediaType> mediaTypes = const <MediaType>[],
    required this.isAdult,
    required this.enabled,
    this.defaultRootFolder,
    this.defaultQualityProfileId,
    Map<String, Object?> extra = const <String, Object?>{},
    required this.createdAt,
    required this.updatedAt,
  }) : mediaTypes = List<MediaType>.unmodifiable(mediaTypes),
       extra = Map<String, Object?>.unmodifiable(extra);

  factory ServiceInstanceRecord.fromRow(Row row) {
    final rawMediaTypes = decodeJsonList(row['media_types_json'] as String);
    final mediaTypes = <MediaType>[
      for (final entry in rawMediaTypes)
        if (entry is String) MediaType.parse(entry),
    ];
    return ServiceInstanceRecord(
      id: row['id'] as String,
      kind: ServiceInstanceKind.parse(row['kind'] as String),
      name: row['name'] as String,
      baseUrl: row['base_url'] as String,
      publicUrl: row['public_url'] as String?,
      apiKey: row['api_key'] as String?,
      webhookSecret: row['webhook_secret'] as String?,
      mediaTypes: mediaTypes,
      isAdult: (row['is_adult'] as int) != 0,
      enabled: (row['enabled'] as int) != 0,
      defaultRootFolder: row['default_root_folder'] as String?,
      defaultQualityProfileId: row['default_quality_profile_id'] as int?,
      extra: decodeJsonMap(row['extra_json'] as String),
      createdAt: DateTime.parse(row['created_at'] as String).toUtc(),
      updatedAt: DateTime.parse(row['updated_at'] as String).toUtc(),
    );
  }

  final String id;
  final ServiceInstanceKind kind;
  final String name;
  final String baseUrl;
  final String? publicUrl;
  final String? apiKey;
  final String? webhookSecret;
  final List<MediaType> mediaTypes;
  final bool isAdult;
  final bool enabled;
  final String? defaultRootFolder;
  final int? defaultQualityProfileId;
  final Map<String, Object?> extra;
  final DateTime createdAt;
  final DateTime updatedAt;

  /// Serializes this instance without leaking [apiKey] or [webhookSecret].
  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'kind': kind.wireValue,
    'name': name,
    'baseUrl': baseUrl,
    if (publicUrl != null) 'publicUrl': publicUrl,
    'apiKeyConfigured': apiKey != null && apiKey!.isNotEmpty,
    'webhookSecretConfigured':
        webhookSecret != null && webhookSecret!.isNotEmpty,
    'mediaTypes': mediaTypes.map((type) => type.wireValue).toList(),
    'isAdult': isAdult,
    'enabled': enabled,
    if (defaultRootFolder != null) 'defaultRootFolder': defaultRootFolder,
    if (defaultQualityProfileId != null)
      'defaultQualityProfileId': defaultQualityProfileId,
    'extra': extra,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };

  @override
  String toString() =>
      'ServiceInstanceRecord(id: $id, kind: ${kind.wireValue}, name: $name, '
      'baseUrl: $baseUrl, apiKey: [REDACTED], webhookSecret: [REDACTED])';
}

/// Synchronized library ownership entry keyed by `(media_type, provider_id, external_id)`.
@immutable
final class LibraryItemRecord {
  LibraryItemRecord({
    required this.mediaType,
    required this.providerId,
    required this.externalId,
    Map<String, String> canonicalIds = const <String, String>{},
    required this.title,
    this.subtitle,
    required this.isAdult,
    this.instanceId,
    this.playbackUrl,
    this.coverRef,
    Map<String, Object?> capabilitiesState = const <String, Object?>{},
    required this.updatedAt,
  }) : canonicalIds = Map<String, String>.unmodifiable(canonicalIds),
       capabilitiesState = Map<String, Object?>.unmodifiable(capabilitiesState);

  factory LibraryItemRecord.fromRow(Row row) {
    final decodedCanonicalIds = decodeJsonMap(
      row['canonical_ids_json'] as String,
    );
    return LibraryItemRecord(
      mediaType: MediaType.parse(row['media_type'] as String),
      providerId: row['provider_id'] as String,
      externalId: row['external_id'] as String,
      canonicalIds: <String, String>{
        for (final entry in decodedCanonicalIds.entries)
          if (entry.value is String) entry.key: entry.value as String,
      },
      title: row['title'] as String,
      subtitle: row['subtitle'] as String?,
      isAdult: (row['is_adult'] as int) != 0,
      instanceId: row['instance_id'] as String?,
      playbackUrl: row['playback_url'] as String?,
      coverRef: row['cover_ref'] as String?,
      capabilitiesState: decodeJsonMap(
        row['capabilities_state_json'] as String,
      ),
      updatedAt: DateTime.parse(row['updated_at'] as String).toUtc(),
    );
  }

  final MediaType mediaType;
  final String providerId;
  final String externalId;
  final Map<String, String> canonicalIds;
  final String title;
  final String? subtitle;
  final bool isAdult;
  final String? instanceId;
  final String? playbackUrl;
  final String? coverRef;
  final Map<String, Object?> capabilitiesState;
  final DateTime updatedAt;

  CanonicalMediaId get id => CanonicalMediaId(
    mediaType: mediaType,
    providerId: providerId,
    externalId: externalId,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id.toJson(),
    'canonicalIds': canonicalIds,
    'title': title,
    if (subtitle != null) 'subtitle': subtitle,
    'isAdult': isAdult,
    if (instanceId != null) 'instanceId': instanceId,
    if (playbackUrl != null) 'playbackUrl': playbackUrl,
    if (coverRef != null) 'coverRef': coverRef,
    'capabilitiesState': capabilitiesState,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };
}

/// Persisted media request dispatched to an external fulfillment service.
@immutable
final class MediaRequestRecord {
  MediaRequestRecord({
    required this.id,
    required this.mediaType,
    required this.providerId,
    required this.externalId,
    required this.title,
    required this.isAdult,
    this.requestedByUserId,
    required this.status,
    this.fulfillmentInstanceId,
    this.remoteRequestId,
    required this.progressPercent,
    required this.stage,
    this.message,
    this.error,
    Map<String, Object?>? releaseOverride,
    Map<String, Object?> options = const <String, Object?>{},
    required this.createdAt,
    required this.updatedAt,
  }) : releaseOverride = releaseOverride == null
           ? null
           : Map<String, Object?>.unmodifiable(releaseOverride),
       options = Map<String, Object?>.unmodifiable(options);

  factory MediaRequestRecord.fromRow(Row row) {
    final rawOverride = row['release_override_json'] as String?;
    return MediaRequestRecord(
      id: row['id'] as int,
      mediaType: MediaType.parse(row['media_type'] as String),
      providerId: row['provider_id'] as String,
      externalId: row['external_id'] as String,
      title: row['title'] as String,
      isAdult: (row['is_adult'] as int) != 0,
      requestedByUserId: row['requested_by_user_id'] as int?,
      status: RequestStatus.parse(row['status'] as String),
      fulfillmentInstanceId: row['fulfillment_instance_id'] as String?,
      remoteRequestId: row['remote_request_id'] as String?,
      progressPercent: (row['progress_percent'] as num).toDouble(),
      stage: row['stage'] as String,
      message: row['message'] as String?,
      error: row['error'] as String?,
      releaseOverride: rawOverride != null ? decodeJsonMap(rawOverride) : null,
      options: decodeJsonMap(row['options_json'] as String),
      createdAt: DateTime.parse(row['created_at'] as String).toUtc(),
      updatedAt: DateTime.parse(row['updated_at'] as String).toUtc(),
    );
  }

  final int id;
  final MediaType mediaType;
  final String providerId;
  final String externalId;
  final String title;
  final bool isAdult;
  final int? requestedByUserId;
  final RequestStatus status;
  final String? fulfillmentInstanceId;
  final String? remoteRequestId;
  final double progressPercent;
  final String stage;
  final String? message;
  final String? error;
  final Map<String, Object?>? releaseOverride;
  final Map<String, Object?> options;
  final DateTime createdAt;
  final DateTime updatedAt;

  CanonicalMediaId get mediaId => CanonicalMediaId(
    mediaType: mediaType,
    providerId: providerId,
    externalId: externalId,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'mediaId': mediaId.toJson(),
    'title': title,
    'isAdult': isAdult,
    if (requestedByUserId != null) 'requestedByUserId': requestedByUserId,
    'status': status.wireValue,
    if (fulfillmentInstanceId != null)
      'fulfillmentInstanceId': fulfillmentInstanceId,
    if (remoteRequestId != null) 'remoteRequestId': remoteRequestId,
    'progressPercent': progressPercent,
    'stage': stage,
    if (message != null) 'message': message,
    if (error != null) 'error': error,
    if (releaseOverride != null) 'releaseOverride': releaseOverride,
    'options': options,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };
}

/// Recorded request quota consumption event.
@immutable
final class QuotaUsageEventRecord {
  const QuotaUsageEventRecord({
    required this.id,
    required this.userId,
    required this.mediaType,
    this.requestId,
    required this.createdAt,
  });

  factory QuotaUsageEventRecord.fromRow(Row row) {
    return QuotaUsageEventRecord(
      id: row['id'] as int,
      userId: row['user_id'] as int,
      mediaType: MediaType.parse(row['media_type'] as String),
      requestId: row['request_id'] as int?,
      createdAt: DateTime.parse(row['created_at'] as String).toUtc(),
    );
  }

  final int id;
  final int userId;
  final MediaType mediaType;
  final int? requestId;
  final DateTime createdAt;
}

/// Match candidate tracked inside `watch_rule_matches` for deduplication.
@immutable
final class WatchRuleMatchCandidate {
  const WatchRuleMatchCandidate({
    required this.mediaType,
    required this.providerId,
    required this.externalId,
    required this.title,
    this.isAdult = false,
    this.coverUrl,
  });

  final MediaType mediaType;
  final String providerId;
  final String externalId;
  final String title;
  final bool isAdult;
  final String? coverUrl;
}

/// Saved watch rule for automated discovery monitoring.
@immutable
final class WatchRuleRecord {
  const WatchRuleRecord({
    required this.id,
    required this.userId,
    required this.name,
    required this.mediaType,
    required this.providerId,
    required this.query,
    required this.maxPages,
    required this.isAdult,
    this.autoRequest = false,
    required this.enabled,
    required this.autoPaused,
    this.lastCheckedAt,
    required this.createdAt,
    required this.updatedAt,
  });

  factory WatchRuleRecord.fromRow(Row row) {
    final rawLastChecked = row['last_checked_at'] as String?;
    return WatchRuleRecord(
      id: row['id'] as int,
      userId: row['user_id'] as int,
      name: row['name'] as String,
      mediaType: MediaType.parse(row['media_type'] as String),
      providerId: row['provider_id'] as String,
      query: row['query'] as String,
      maxPages: row['max_pages'] as int,
      isAdult: (row['is_adult'] as int) != 0,
      autoRequest: (row['auto_request'] as int) != 0,
      enabled: (row['enabled'] as int) != 0,
      autoPaused: (row['auto_paused'] as int) != 0,
      lastCheckedAt: rawLastChecked != null
          ? DateTime.parse(rawLastChecked).toUtc()
          : null,
      createdAt: DateTime.parse(row['created_at'] as String).toUtc(),
      updatedAt: DateTime.parse(row['updated_at'] as String).toUtc(),
    );
  }

  final int id;
  final int userId;
  final String name;
  final MediaType mediaType;
  final String providerId;
  final String query;
  final int maxPages;
  final bool isAdult;
  final bool autoRequest;
  final bool enabled;
  final bool autoPaused;
  final DateTime? lastCheckedAt;
  final DateTime createdAt;
  final DateTime updatedAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'userId': userId,
    'name': name,
    'mediaType': mediaType.wireValue,
    'providerId': providerId,
    'query': query,
    'maxPages': maxPages,
    'isAdult': isAdult,
    'autoRequest': autoRequest,
    'enabled': enabled,
    'autoPaused': autoPaused,
    if (lastCheckedAt != null)
      'lastCheckedAt': lastCheckedAt!.toUtc().toIso8601String(),
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };
}

/// Decodes a JSON object string into a typed map, throwing [FormatException]
/// if malformed.
Map<String, Object?> decodeJsonMap(String rawJson) {
  final decoded = jsonDecode(rawJson);
  if (decoded is Map<String, Object?>) {
    return decoded;
  }
  if (decoded is Map) {
    return <String, Object?>{
      for (final entry in decoded.entries)
        if (entry.key is String) entry.key as String: entry.value,
    };
  }
  throw const FormatException('Expected JSON object in database column.');
}

/// Decodes a JSON array string into a list, throwing [FormatException] if
/// malformed.
List<Object?> decodeJsonList(String rawJson) {
  final decoded = jsonDecode(rawJson);
  if (decoded is List<Object?>) {
    return decoded;
  }
  if (decoded is List) {
    return List<Object?>.from(decoded);
  }
  throw const FormatException('Expected JSON array in database column.');
}

/// Formats [timestamp] (or the current time) as a fixed-width UTC ISO-8601
/// string safe for SQLite lexicographic ordering and index comparisons.
String sqliteUtcNow([DateTime? timestamp]) =>
    formatSqliteUtcTimestamp(timestamp ?? DateTime.now());

/// Trims [value] and throws [ValidationError] if the result is empty.
String requireNonEmptyText(String value, String fieldName) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) {
    throw ValidationError('$fieldName must not be empty.');
  }
  return trimmed;
}

/// Trims [value] and returns `null` when absent or blank.
String? normalizeOptionalText(String? value) {
  if (value == null) {
    return null;
  }
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}
