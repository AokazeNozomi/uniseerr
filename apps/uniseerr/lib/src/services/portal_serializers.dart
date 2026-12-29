import 'package:uniseerr_core/uniseerr_core.dart';

import '../config/uniseerr_config.dart';
import '../domain/media_identity.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';

/// Shared JSON serializers matching `frontend/src/core/api/types.ts` 1:1.
final class PortalSerializers {
  const PortalSerializers._();

  static const int defaultWeeklyQuotaSetting = 10;

  /// Reads the authoritative server-level `allowAdultContent` flag from
  /// `app_settings`, falling back to [config.allowAdultContent].
  static bool readServerAllowAdult(
    UniseerrDatabase database,
    UniseerrConfig config,
  ) {
    final stored = database.settings.get('allowAdultContent');
    if (stored == null) {
      return config.allowAdultContent;
    }
    return stored.trim().toLowerCase() == 'true';
  }

  /// Reads enabled media domains from `app_settings`.
  ///
  /// Returns all domains only when the setting has never been stored (`null`);
  /// an explicitly empty stored value disables all domains.
  static List<MediaType> readEnabledDomains(UniseerrDatabase database) {
    final raw = database.settings.get('enabledDomains');
    if (raw == null) {
      return MediaType.values;
    }
    if (raw.trim().isEmpty) {
      return const <MediaType>[];
    }
    final parsed = <MediaType>[];
    for (final segment in raw.split(',')) {
      final mediaType = MediaType.tryParse(segment);
      if (mediaType != null && !parsed.contains(mediaType)) {
        parsed.add(mediaType);
      }
    }
    return parsed;
  }

  /// Reads the default weekly request quota from `app_settings`.
  static int readDefaultQuota(UniseerrDatabase database) {
    final raw = database.settings.get('defaultQuota');
    if (raw == null) {
      return defaultWeeklyQuotaSetting;
    }
    final parsed = int.tryParse(raw.trim());
    if (parsed == null || parsed < 0) {
      return defaultWeeklyQuotaSetting;
    }
    return parsed;
  }

  /// Serializes a [UserRecord] into the frontend `UserProfile` shape without
  /// ever leaking `passwordHash`.
  static Map<String, Object?> userProfile(
    UserRecord user, {
    int? quotaUsed,
    int defaultQuota = defaultWeeklyQuotaSetting,
  }) => <String, Object?>{
    'id': '${user.id}',
    'username': user.username,
    'displayName': user.displayName,
    if (user.email != null) 'email': user.email,
    'role': user.role.wireValue,
    'allowAdult': user.allowAdult,
    'autoApprove': user.autoApprove,
    'quotaLimit': user.quotaLimit ?? defaultQuota,
    'quotaUsed': ?quotaUsed,
    'enabled': user.isActive,
    'createdAt': user.createdAt.toUtc().toIso8601String(),
  };

  /// Serializes a [ServiceInstanceRecord] into the frontend `ServiceInstance`
  /// shape without ever leaking `apiKey` or `webhookSecret`.
  static Map<String, Object?> serviceInstance(ServiceInstanceRecord instance) {
    final lastTestStatus = instance.extra['lastTestStatus'];
    final lastTestMessage = instance.extra['lastTestMessage'];
    final lastTestedAt = instance.extra['lastTestedAt'];
    final isDefault = instance.extra['isDefault'] == true;
    final is4k = instance.extra['is4k'] == true;
    final defaultScryerQualityProfileId =
        instance.extra['defaultScryerQualityProfileId'];
    final defaultScryerLibraryId = instance.extra['defaultScryerLibraryId'];
    final rawDefaultTags = instance.extra['defaultTags'];
    final defaultTags = rawDefaultTags is List
        ? <String>[
            for (final entry in rawDefaultTags)
              if (entry is String && entry.trim().isNotEmpty) entry.trim(),
          ]
        : const <String>[];
    final apiKeySet = instance.apiKey != null && instance.apiKey!.isNotEmpty;
    final webhookSecretSet =
        instance.webhookSecret != null && instance.webhookSecret!.isNotEmpty;
    return <String, Object?>{
      'id': instance.id,
      'name': instance.name,
      'kind': instance.kind.wireValue,
      'baseUrl': instance.baseUrl,
      if (instance.publicUrl != null) 'publicUrl': instance.publicUrl,
      'enabled': instance.enabled,
      'isDefault': isDefault,
      'is4k': is4k,
      'isAdult': instance.isAdult,
      'mediaTypes': instance.mediaTypes
          .map((type) => type.wireValue)
          .toList(growable: false),
      'apiKeySet': apiKeySet,
      'webhookSecretSet': webhookSecretSet,
      if (instance.defaultRootFolder != null)
        'defaultRootFolder': instance.defaultRootFolder,
      if (instance.defaultQualityProfileId != null)
        'defaultQualityProfileId': instance.defaultQualityProfileId,
      if (defaultScryerQualityProfileId is String &&
          defaultScryerQualityProfileId.isNotEmpty)
        'defaultScryerQualityProfileId': defaultScryerQualityProfileId,
      if (defaultScryerLibraryId is String && defaultScryerLibraryId.isNotEmpty)
        'defaultScryerLibraryId': defaultScryerLibraryId,
      if (defaultTags.isNotEmpty) 'defaultTags': defaultTags,
      if (lastTestStatus is String && lastTestStatus.isNotEmpty)
        'lastTestStatus': lastTestStatus,
      if (lastTestMessage is String && lastTestMessage.isNotEmpty)
        'lastTestMessage': lastTestMessage,
      if (lastTestedAt is String && lastTestedAt.isNotEmpty)
        'lastTestedAt': lastTestedAt,
    };
  }

  /// Maps internal [RequestStatus] values to the frontend `RequestStatus`
  /// vocabulary (`submitted` -> `queued`, `denied` -> `declined`).
  static String requestStatusForClient(RequestStatus status) =>
      switch (status) {
        RequestStatus.submitted => 'queued',
        RequestStatus.denied => 'declined',
        _ => status.wireValue,
      };

  /// Parses a [MediaType] value or throws [ValidationError] (`400`).
  static MediaType parseMediaType(String rawValue) {
    try {
      return MediaType.parse(rawValue);
    } on FormatException catch (error) {
      throw ValidationError(error.message);
    }
  }

  /// Parses a [ServiceInstanceKind] value or throws [ValidationError] (`400`).
  static ServiceInstanceKind parseServiceInstanceKind(String rawValue) {
    try {
      return ServiceInstanceKind.parse(rawValue);
    } on FormatException catch (error) {
      throw ValidationError(error.message);
    }
  }

  /// Parses a [UserRole] value or throws [ValidationError] (`400`).
  static UserRole parseUserRole(String rawValue) {
    try {
      return UserRole.parse(rawValue);
    } on FormatException catch (error) {
      throw ValidationError(error.message);
    }
  }

  /// Parses a request status query filter (including frontend aliases `queued`
  /// and `declined`) or throws [ValidationError] (`400`).
  static RequestStatus parseRequestStatusFilter(String rawValue) {
    final normalized = rawValue.trim().toLowerCase();
    if (normalized == 'queued') {
      return RequestStatus.submitted;
    }
    if (normalized == 'declined') {
      return RequestStatus.denied;
    }
    try {
      return RequestStatus.parse(normalized);
    } on FormatException catch (error) {
      throw ValidationError(error.message);
    }
  }

  /// Validates an internal HTTP/HTTPS base URL or throws [ValidationError]
  /// (`400`).
  static Uri parseBaseUri(String rawUrl) {
    try {
      return ServiceHttpClient.normalizeServiceBaseUri(rawUrl);
    } on ArgumentError catch (error) {
      throw ValidationError(
        error.message?.toString() ?? 'Invalid service base URL.',
      );
    } on FormatException catch (error) {
      throw ValidationError(error.message);
    }
  }

  /// Serializes a [MediaRequestRecord] into the frontend `MediaRequest` shape.
  static Map<String, Object?> mediaRequest(
    MediaRequestRecord request, {
    String? requestedByUsername,
    String? targetInstanceName,
    String? coverUrl,
  }) {
    final resolvedCover =
        coverUrl ??
        (request.options['coverUrl'] is String
            ? request.options['coverUrl'] as String
            : null);
    final note = request.options['note'] is String
        ? request.options['note'] as String
        : null;
    final rawSeasons = request.options['seasons'];
    final seasons = rawSeasons is List
        ? <int>[
            for (final entry in rawSeasons)
              if (entry is int && entry >= 0) entry,
          ]
        : null;
    final rawMonitorType = request.options['monitorType'];
    final monitorType =
        rawMonitorType is String && rawMonitorType.trim().isNotEmpty
        ? rawMonitorType.trim()
        : null;
    final externalIds = sanitizeExternalIds(request.options['externalIds']);
    return <String, Object?>{
      'id': '${request.id}',
      'mediaType': request.mediaType.wireValue,
      'providerId': request.providerId,
      'externalId': request.externalId,
      'title': request.title,
      if (resolvedCover != null && resolvedCover.isNotEmpty)
        'coverUrl': resolvedCover,
      'status': requestStatusForClient(request.status),
      'progress': request.progressPercent,
      'stage': request.stage,
      'isAdult': request.isAdult,
      'is4k': request.options['is4k'] == true,
      if (request.requestedByUserId != null)
        'requestedBy': '${request.requestedByUserId}',
      if (requestedByUsername != null && requestedByUsername.isNotEmpty)
        'requestedByUsername': requestedByUsername,
      if (request.fulfillmentInstanceId != null)
        'fulfillmentInstanceId': request.fulfillmentInstanceId,
      if (targetInstanceName != null && targetInstanceName.isNotEmpty)
        'targetInstanceName': targetInstanceName,
      if (note != null && note.isNotEmpty) 'note': note,
      if (request.message != null) 'message': request.message,
      if (request.error != null) 'error': request.error,
      'externalIds': ?externalIds,
      if (seasons != null && seasons.isNotEmpty) 'seasons': seasons,
      'monitorType': ?monitorType,
      'createdAt': request.createdAt.toUtc().toIso8601String(),
      'updatedAt': request.updatedAt.toUtc().toIso8601String(),
    };
  }

  /// Serializes a [CatalogItem] into the frontend `MediaItem` shape.
  static Map<String, Object?> mediaItem(
    CatalogItem item, {
    String? coverUrl,
    String availabilityStatus = 'none',
    List<Map<String, Object?>> mediaServerLinks =
        const <Map<String, Object?>>[],
  }) {
    final year = parseYear(item.releaseDate);
    final rawRating =
        item.metrics['voteAverage'] ?? item.metrics['averageScore'];
    final rating = rawRating is num ? rawRating.toDouble() : null;
    final resolvedCover =
        coverUrl ??
        (item.coverRef != null && item.coverRef!.startsWith('/')
            ? item.coverRef
            : null);
    return <String, Object?>{
      'mediaType': item.id.mediaType.wireValue,
      'providerId': item.id.providerId,
      'externalId': item.id.externalId,
      'title': item.title,
      if (item.subtitle != null) 'subtitle': item.subtitle,
      'year': ?year,
      if (resolvedCover != null && resolvedCover.isNotEmpty)
        'coverUrl': resolvedCover,
      if (item.canonicalUrl != null && item.canonicalUrl!.isNotEmpty)
        'canonicalUrl': item.canonicalUrl,
      if (item.overview != null) 'overview': item.overview,
      'rating': ?rating,
      if (item.language != null && item.language!.isNotEmpty)
        'language': item.language,
      'isAdult': item.isAdult,
      'availabilityStatus': availabilityStatus,
      if (item.tags.isNotEmpty) 'tags': item.tags,
      if (mediaServerLinks.isNotEmpty) 'mediaServerLinks': mediaServerLinks,
    };
  }

  /// Serializes an [ApiKeyRecord] into the frontend `PersonalApiKey` shape.
  static Map<String, Object?> personalApiKey(ApiKeyRecord record) =>
      <String, Object?>{
        'id': '${record.id}',
        'name': record.name,
        'prefix': record.keyPrefix,
        'createdAt': record.createdAt.toUtc().toIso8601String(),
        if (record.lastUsedAt != null)
          'lastUsedAt': record.lastUsedAt!.toUtc().toIso8601String(),
      };

  /// Serializes a [LibraryItemRecord] into the frontend `LibraryItem` shape.
  static Map<String, Object?> libraryItem(
    LibraryItemRecord item, {
    String? sourceInstanceName,
    String? coverUrl,
  }) {
    final mediaServerLinks = <Map<String, Object?>>[];
    if (item.playbackUrl != null && item.playbackUrl!.isNotEmpty) {
      mediaServerLinks.add(<String, Object?>{
        'label': sourceInstanceName != null
            ? 'Open in $sourceInstanceName'
            : 'Open',
        'service': sourceInstanceName ?? (item.instanceId ?? 'media-server'),
        'url': item.playbackUrl,
      });
    }
    final capabilities = _extractCapabilities(item.capabilitiesState);
    final rawLrcMode = item.capabilitiesState['lrcMode'];
    final lrcMode = switch (rawLrcMode) {
      'bilingual' => 'bilingual',
      'en-only' || 'en' => 'en-only',
      _ => null,
    };
    final resolvedCover =
        coverUrl ??
        (item.coverRef != null && item.coverRef!.startsWith('/')
            ? item.coverRef
            : null);
    return <String, Object?>{
      'id': item.id.key,
      'mediaType': item.mediaType.wireValue,
      'providerId': item.providerId,
      'externalId': item.externalId,
      'title': item.title,
      if (resolvedCover != null && resolvedCover.isNotEmpty)
        'coverUrl': resolvedCover,
      'isAdult': item.isAdult,
      if (sourceInstanceName != null && sourceInstanceName.isNotEmpty)
        'sourceInstanceName': sourceInstanceName,
      'lrcMode': ?lrcMode,
      'capabilities': capabilities,
      if (mediaServerLinks.isNotEmpty) 'mediaServerLinks': mediaServerLinks,
      'addedAt': item.updatedAt.toUtc().toIso8601String(),
    };
  }

  /// Serializes `app_settings` without leaking write-only webhook URLs or
  /// signing secrets.
  static Map<String, Object?> appSettings(
    UniseerrDatabase database,
    UniseerrConfig config,
  ) {
    final sfwWebhookUrl = database.settings.get('sfwWebhookUrl');
    final adultWebhookUrl = database.settings.get('adultWebhookUrl');
    final webhookSecret = database.settings.get('webhookSecret');
    return <String, Object?>{
      'allowAdultContent': readServerAllowAdult(database, config),
      'enabledDomains': readEnabledDomains(database)
          .map((domain) => domain.wireValue)
          .toList(growable: false),
      'defaultQuota': readDefaultQuota(database),
      'sfwWebhookUrlSet': sfwWebhookUrl != null && sfwWebhookUrl.isNotEmpty,
      'adultWebhookUrlSet':
          adultWebhookUrl != null && adultWebhookUrl.isNotEmpty,
      'webhookSecretSet': webhookSecret != null && webhookSecret.isNotEmpty,
    };
  }

  /// Builds a typed [ValidationError] when a required non-empty string field is
  /// missing from a JSON payload.
  static String requireString(Map<String, Object?> json, String key) {
    final value = json[key];
    if (value is! String || value.trim().isEmpty) {
      throw ValidationError('Field "$key" must be a non-empty string.');
    }
    return value.trim();
  }

  /// Returns a required non-empty string field without trimming leading or
  /// trailing whitespace (used for passwords).
  static String requireRawString(Map<String, Object?> json, String key) {
    final value = json[key];
    if (value is! String || value.isEmpty) {
      throw ValidationError('Field "$key" must be a non-empty string.');
    }
    return value;
  }

  /// Validates an identifier against lowercase alphanumeric, hyphen, and
  /// underscore characters (max 64 chars) and returns the normalized value.
  static final RegExp safeIdPattern = RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$');

  static String validateSafeId(String rawId, {required String label}) {
    final normalized = rawId.trim().toLowerCase();
    if (!safeIdPattern.hasMatch(normalized)) {
      throw ValidationError(
        'Invalid $label "$rawId". Must contain only lowercase letters, digits, hyphens, or underscores.',
      );
    }
    return normalized;
  }

  /// Parses and deduplicates (case-insensitively) an optional string tag list
  /// from [json] under [key].
  static List<String> parseTagsList(Map<String, Object?> json, String key) {
    if (!json.containsKey(key) || json[key] == null) {
      return const <String>[];
    }
    final raw = json[key];
    if (raw is! List) {
      throw ValidationError('Field "$key" must be an array of strings.');
    }
    final result = <String>[];
    final seenLower = <String>{};
    for (final entry in raw) {
      if (entry is! String) {
        throw ValidationError('Field "$key" entries must be strings.');
      }
      final trimmed = entry.trim();
      if (trimmed.isEmpty) {
        continue;
      }
      if (seenLower.add(trimmed.toLowerCase())) {
        result.add(trimmed);
      }
    }
    return result;
  }

  /// Reads an optional trimmed string from a JSON map.
  static String? optionalString(Map<String, Object?> json, String key) {
    final value = json[key];
    if (value is String && value.trim().isNotEmpty) {
      return value.trim();
    }
    return null;
  }

  /// Parses a 4-digit year prefix from a release date string if present.
  static int? parseYear(String? releaseDate) {
    if (releaseDate == null || releaseDate.length < 4) {
      return null;
    }
    return int.tryParse(releaseDate.substring(0, 4));
  }

  /// Returns a sanitized `externalIds` map containing only non-empty string
  /// keys mapped to `int` or non-empty trimmed `String` values.
  static Map<String, Object?>? sanitizeExternalIds(Object? raw) {
    if (raw is! Map) {
      return null;
    }
    final sanitized = <String, Object?>{};
    for (final entry in raw.entries) {
      if (entry.key is! String) {
        continue;
      }
      final key = (entry.key as String).trim();
      if (key.isEmpty) {
        continue;
      }
      final value = entry.value;
      if (value is int) {
        sanitized[key] = value;
      } else if (value is String && value.trim().isNotEmpty) {
        sanitized[key] = value.trim();
      }
    }
    return sanitized.isEmpty ? null : sanitized;
  }

  static Map<String, Object?> _extractCapabilities(
    Map<String, Object?> capabilitiesState,
  ) {
    final capabilities = <String, Object?>{};
    final nested = capabilitiesState['capabilities'];
    if (nested is Map) {
      for (final entry in nested.entries) {
        if (entry.key is String) {
          capabilities[entry.key as String] = entry.value;
        }
      }
    }
    return capabilities;
  }
}
