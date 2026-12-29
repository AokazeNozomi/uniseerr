import 'package:meta/meta.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/media_identity.dart';
import '../storage/uniseerr_models.dart';
import 'portal_serializers.dart';

/// Parsed and validated input for `POST /api/v1/requests`.
@immutable
final class CreateRequestInput {
  const CreateRequestInput({
    required this.mediaId,
    required this.title,
    required this.rawIsAdult,
    this.coverUrl,
    this.sourceUrl,
    required this.hasExplicitTranslate,
    required this.translate,
    required this.is4k,
    required this.hasAdminRoutingOverride,
    this.requestedByUserId,
    this.targetInstanceId,
    this.rootFolderPath,
    this.qualityProfileId,
    this.libraryId,
    required this.tags,
    required this.genres,
    required this.languages,
    required this.externalIds,
    this.seasons,
    this.monitorType,
    required this.sanitizedOptions,
    this.note,
  });

  final CanonicalMediaId mediaId;
  final String title;
  final bool rawIsAdult;
  final String? coverUrl;
  final String? sourceUrl;
  final bool hasExplicitTranslate;
  final bool translate;
  final bool is4k;
  final bool hasAdminRoutingOverride;
  final int? requestedByUserId;
  final String? targetInstanceId;
  final String? rootFolderPath;
  final Object? qualityProfileId;
  final String? libraryId;
  final List<String> tags;
  final List<String> genres;
  final List<String> languages;
  final Map<String, Object?> externalIds;
  final List<int>? seasons;
  final String? monitorType;
  final Map<String, Object?> sanitizedOptions;
  final String? note;
}

/// Parsed and validated input for `POST /api/v1/requests/translate`.
@immutable
final class CreateTranslationRequestInput {
  const CreateTranslationRequestInput({
    required this.mediaId,
    required this.title,
    required this.rawIsAdult,
    this.coverUrl,
    this.sourceUrl,
    required this.is4k,
    this.targetInstanceId,
    required this.externalIds,
    required this.sanitizedOptions,
    this.note,
  });

  final CanonicalMediaId mediaId;
  final String title;
  final bool rawIsAdult;
  final String? coverUrl;
  final String? sourceUrl;
  final bool is4k;
  final String? targetInstanceId;
  final Map<String, Object?> externalIds;
  final Map<String, Object?> sanitizedOptions;
  final String? note;
}

/// Parsed and validated option mutations for `PATCH /api/v1/requests/<id>`.
@immutable
final class UpdateRequestInput {
  const UpdateRequestInput({
    required this.hasTargetInstanceId,
    this.targetInstanceId,
    required this.optionUpdates,
    required this.optionRemovals,
  });

  final bool hasTargetInstanceId;
  final String? targetInstanceId;
  final Map<String, Object?> optionUpdates;
  final Set<String> optionRemovals;
}

/// Parsed and validated optional routing overrides for
/// `POST /api/v1/requests/<id>/dispatch`.
@immutable
final class DispatchRequestInput {
  const DispatchRequestInput({
    this.targetInstanceId,
    this.rootFolderPath,
    this.qualityProfileId,
    this.libraryId,
    required this.hasTags,
    required this.tags,
  });

  final String? targetInstanceId;
  final String? rootFolderPath;
  final Object? qualityProfileId;
  final String? libraryId;
  final bool hasTags;
  final List<String> tags;
}

/// Single source of validation and typed option extraction for UniSeerr media
/// requests.
final class RequestPayloadParser {
  const RequestPayloadParser._();

  static const Set<String> reservedOptionKeys = <String>{
    'coverUrl',
    'targetInstanceId',
    'note',
    'releaseId',
    'releaseTitle',
    'sourceUrl',
    'canonicalUrl',
    'translate',
    'translateOnly',
    'targetRemoteRequestId',
    'is4k',
    'rootFolderPath',
    'qualityProfileId',
    'libraryId',
    'tags',
    'externalIds',
    'seasons',
    'monitorType',
  };

  static const Set<String> allowedMonitorTypes = <String>{
    'all',
    'future',
    'missing_and_future',
    'specific_seasons',
  };

  static const Set<String> allowedExternalIdKeys = <String>{
    'tvdbId',
    'tmdbId',
    'imdbId',
    'anilistId',
  };

  static const Set<String> adminRoutingOptionKeys = <String>{
    'targetInstanceId',
    'rootFolderPath',
    'qualityProfileId',
    'libraryId',
    'tags',
  };

  static const Set<String> fulfillmentOptionAllowlist = <String>{
    'sourceLanguage',
    'targetLanguage',
    'lrcMode',
  };

  static const Set<String> _allowedLrcModes = <String>{'en-only', 'bilingual'};
  static final RegExp _invalidCoverUrlPattern = RegExp(r'[\s\x00-\x1f\x7f]');

  static CreateRequestInput parseCreateRequest(Map<String, Object?> payload) {
    final mediaType = PortalSerializers.parseMediaType(
      PortalSerializers.requireString(payload, 'mediaType'),
    );
    final providerId = PortalSerializers.requireString(
      payload,
      'providerId',
    ).toLowerCase();
    final externalId = PortalSerializers.requireString(payload, 'externalId');
    final title = PortalSerializers.requireString(payload, 'title');
    final rawIsAdult = payload['isAdult'];
    if (rawIsAdult is! bool) {
      throw const ValidationError(
        'Field "isAdult" must be explicitly supplied as a boolean.',
      );
    }

    final coverUrl = PortalSerializers.optionalString(payload, 'coverUrl');
    validateCoverUrl(coverUrl);
    final sourceUrl = parseSourceUrl(payload);
    final rawTranslate = payload['translate'];
    if (rawTranslate != null && rawTranslate is! bool) {
      throw const ValidationError('Field "translate" must be a boolean.');
    }
    final rawIs4k = payload['is4k'];
    if (rawIs4k != null && rawIs4k is! bool) {
      throw const ValidationError('Field "is4k" must be a boolean.');
    }
    final hasAdminRoutingOverride = adminRoutingOptionKeys.any(
      (key) => payload.containsKey(key) && payload[key] != null,
    );
    final sanitizedOptions = _extractSanitizedOptions(payload);
    validateTranslationOptions(sanitizedOptions);

    return CreateRequestInput(
      mediaId: CanonicalMediaId(
        mediaType: mediaType,
        providerId: providerId,
        externalId: externalId,
      ),
      title: title,
      rawIsAdult: rawIsAdult,
      coverUrl: coverUrl,
      sourceUrl: sourceUrl,
      hasExplicitTranslate: rawTranslate != null,
      translate: rawTranslate == true,
      is4k: rawIs4k == true,
      hasAdminRoutingOverride: hasAdminRoutingOverride,
      requestedByUserId: parseOptionalRequestedByUserId(payload),
      targetInstanceId: parseOptionalNonBlankString(
        payload,
        'targetInstanceId',
      ),
      rootFolderPath: parseOptionalNonBlankString(payload, 'rootFolderPath'),
      qualityProfileId: parseOptionalQualityProfileId(
        payload,
        'qualityProfileId',
      ),
      libraryId: parseOptionalNonBlankString(payload, 'libraryId'),
      tags: PortalSerializers.parseTagsList(payload, 'tags'),
      genres: PortalSerializers.parseTagsList(payload, 'genres'),
      languages: PortalSerializers.parseTagsList(payload, 'languages'),
      externalIds: parseOptionalExternalIds(payload),
      seasons: parseOptionalSeasons(payload),
      monitorType: parseOptionalMonitorType(payload),
      sanitizedOptions: sanitizedOptions,
      note: PortalSerializers.optionalString(payload, 'note'),
    );
  }

  static CreateTranslationRequestInput parseCreateTranslationRequest(
    Map<String, Object?> payload,
  ) {
    final mediaType = PortalSerializers.parseMediaType(
      PortalSerializers.requireString(payload, 'mediaType'),
    );
    final providerId = PortalSerializers.requireString(
      payload,
      'providerId',
    ).toLowerCase();
    final externalId = PortalSerializers.requireString(payload, 'externalId');
    final title = PortalSerializers.requireString(payload, 'title');
    final rawIsAdult = payload['isAdult'];
    if (rawIsAdult is! bool) {
      throw const ValidationError(
        'Field "isAdult" must be explicitly supplied as a boolean.',
      );
    }

    final coverUrl = PortalSerializers.optionalString(payload, 'coverUrl');
    validateCoverUrl(coverUrl);
    final sourceUrl = parseSourceUrl(payload);
    final rawIs4k = payload['is4k'];
    if (rawIs4k != null && rawIs4k is! bool) {
      throw const ValidationError('Field "is4k" must be a boolean.');
    }
    final sanitizedOptions = _extractSanitizedOptions(payload);
    validateTranslationOptions(sanitizedOptions);

    return CreateTranslationRequestInput(
      mediaId: CanonicalMediaId(
        mediaType: mediaType,
        providerId: providerId,
        externalId: externalId,
      ),
      title: title,
      rawIsAdult: rawIsAdult,
      coverUrl: coverUrl,
      sourceUrl: sourceUrl,
      is4k: rawIs4k == true,
      targetInstanceId: parseOptionalNonBlankString(
        payload,
        'targetInstanceId',
      ),
      externalIds: parseOptionalExternalIds(payload),
      sanitizedOptions: sanitizedOptions,
      note: PortalSerializers.optionalString(payload, 'note'),
    );
  }

  static UpdateRequestInput parseUpdateRequest(Map<String, Object?> payload) {
    final optionUpdates = <String, Object?>{};
    final optionRemovals = <String>{};
    var hasTargetInstanceId = false;
    String? targetInstanceId;

    if (payload.containsKey('targetInstanceId')) {
      hasTargetInstanceId = true;
      final rawTarget = payload['targetInstanceId'];
      if (rawTarget == null ||
          (rawTarget is String && rawTarget.trim().isEmpty)) {
        optionRemovals.add('targetInstanceId');
      } else {
        if (rawTarget is! String) {
          throw const ValidationError(
            'Field "targetInstanceId" must be a non-empty string.',
          );
        }
        targetInstanceId = rawTarget.trim();
        optionUpdates['targetInstanceId'] = targetInstanceId;
      }
    }

    if (payload.containsKey('rootFolderPath')) {
      final raw = payload['rootFolderPath'];
      if (raw == null || (raw is String && raw.trim().isEmpty)) {
        optionRemovals.add('rootFolderPath');
      } else {
        optionUpdates['rootFolderPath'] = parseOptionalNonBlankString(
          payload,
          'rootFolderPath',
        );
      }
    }

    if (payload.containsKey('qualityProfileId')) {
      final raw = payload['qualityProfileId'];
      if (raw == null || (raw is String && raw.trim().isEmpty)) {
        optionRemovals.add('qualityProfileId');
      } else {
        optionUpdates['qualityProfileId'] = parseOptionalQualityProfileId(
          payload,
          'qualityProfileId',
        );
      }
    }

    if (payload.containsKey('libraryId')) {
      final raw = payload['libraryId'];
      if (raw == null || (raw is String && raw.trim().isEmpty)) {
        optionRemovals.add('libraryId');
      } else {
        optionUpdates['libraryId'] = parseOptionalNonBlankString(
          payload,
          'libraryId',
        );
      }
    }

    if (payload.containsKey('tags')) {
      final parsedTags = PortalSerializers.parseTagsList(payload, 'tags');
      if (parsedTags.isEmpty) {
        optionRemovals.add('tags');
      } else {
        optionUpdates['tags'] = parsedTags;
      }
    }

    if (payload.containsKey('seasons')) {
      final parsedSeasons = parseOptionalSeasons(payload);
      if (parsedSeasons == null) {
        optionRemovals.add('seasons');
      } else {
        optionUpdates['seasons'] = parsedSeasons;
      }
    }

    if (payload.containsKey('monitorType')) {
      final parsedMonitorType = parseOptionalMonitorType(payload);
      if (parsedMonitorType == null) {
        optionRemovals.add('monitorType');
      } else {
        optionUpdates['monitorType'] = parsedMonitorType;
      }
    }

    if (payload.containsKey('translate')) {
      final raw = payload['translate'];
      if (raw is! bool) {
        throw const ValidationError('Field "translate" must be a boolean.');
      }
      optionUpdates['translate'] = raw;
    }

    if (payload.containsKey('is4k')) {
      final raw = payload['is4k'];
      if (raw is! bool) {
        throw const ValidationError('Field "is4k" must be a boolean.');
      }
      optionUpdates['is4k'] = raw;
    }

    if (payload.containsKey('note')) {
      final raw = payload['note'];
      if (raw == null || (raw is String && raw.trim().isEmpty)) {
        optionRemovals.add('note');
      } else if (raw is! String) {
        throw const ValidationError('Field "note" must be a string.');
      } else {
        optionUpdates['note'] = raw.trim();
      }
    }

    return UpdateRequestInput(
      hasTargetInstanceId: hasTargetInstanceId,
      targetInstanceId: targetInstanceId,
      optionUpdates: optionUpdates,
      optionRemovals: optionRemovals,
    );
  }

  static DispatchRequestInput parseDispatchRequest(
    Map<String, Object?> payload,
  ) => DispatchRequestInput(
    targetInstanceId: parseOptionalNonBlankString(payload, 'targetInstanceId'),
    rootFolderPath: parseOptionalNonBlankString(payload, 'rootFolderPath'),
    qualityProfileId: parseOptionalQualityProfileId(
      payload,
      'qualityProfileId',
    ),
    libraryId: parseOptionalNonBlankString(payload, 'libraryId'),
    hasTags: payload.containsKey('tags'),
    tags: PortalSerializers.parseTagsList(payload, 'tags'),
  );

  static Map<String, Object?> _extractSanitizedOptions(
    Map<String, Object?> payload,
  ) => <String, Object?>{
    if (payload['options'] is Map)
      for (final entry in (payload['options'] as Map).entries)
        if (entry.key is String && !reservedOptionKeys.contains(entry.key))
          entry.key as String: entry.value,
  };

  static void validateCoverUrl(String? coverUrl) {
    if (coverUrl == null) {
      return;
    }
    const coverPrefix = '/api/v1/covers/';
    if (!coverUrl.startsWith(coverPrefix) ||
        coverUrl.length == coverPrefix.length ||
        coverUrl.contains('//') ||
        coverUrl.contains(r'\') ||
        coverUrl.contains('?') ||
        coverUrl.contains('#') ||
        _invalidCoverUrlPattern.hasMatch(coverUrl)) {
      throw const ValidationError(
        'Field "coverUrl" must be a relative /api/v1/covers/ path.',
      );
    }
    final suffix = coverUrl.substring(coverPrefix.length);
    final rawSegments = suffix.split('/');
    final decodedSegments = <String>[];
    for (final rawSegment in rawSegments) {
      if (rawSegment.isEmpty || rawSegment == '.' || rawSegment == '..') {
        throw const ValidationError(
          'Field "coverUrl" must be a relative /api/v1/covers/ path.',
        );
      }
      final String decoded;
      try {
        decoded = Uri.decodeComponent(rawSegment);
      } on ArgumentError {
        throw const ValidationError(
          'Field "coverUrl" must be a relative /api/v1/covers/ path.',
        );
      } on FormatException {
        throw const ValidationError(
          'Field "coverUrl" must be a relative /api/v1/covers/ path.',
        );
      }
      if (decoded.isEmpty ||
          decoded == '.' ||
          decoded == '..' ||
          decoded.contains(r'\') ||
          decoded.contains('?') ||
          decoded.contains('#') ||
          _invalidCoverUrlPattern.hasMatch(decoded)) {
        throw const ValidationError(
          'Field "coverUrl" must be a relative /api/v1/covers/ path.',
        );
      }
      decodedSegments.add(decoded);
    }
    if (rawSegments.first == 'token' || decodedSegments.first == 'token') {
      if (rawSegments.length != 2 || suffix.contains('%')) {
        throw const ValidationError(
          'Field "coverUrl" must be a relative /api/v1/covers/ path.',
        );
      }
    }
  }

  static String? parseSourceUrl(Map<String, Object?> payload) {
    final String fieldName;
    final Object? raw;
    if (payload.containsKey('sourceUrl') && payload['sourceUrl'] != null) {
      fieldName = 'sourceUrl';
      raw = payload['sourceUrl'];
    } else if (payload.containsKey('canonicalUrl') &&
        payload['canonicalUrl'] != null) {
      fieldName = 'canonicalUrl';
      raw = payload['canonicalUrl'];
    } else {
      return null;
    }
    if (raw is! String) {
      throw ValidationError('Field "$fieldName" must be a string.');
    }
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    final validated = validateStrictPublicHttpUrl(trimmed, httpsOnly: true);
    if (validated == null) {
      throw ValidationError(
        'Field "$fieldName" must be a valid public HTTPS URL.',
      );
    }
    return validated.toString();
  }

  static void validateTranslationOptions(Map<String, Object?> options) {
    for (final langKey in const <String>['sourceLanguage', 'targetLanguage']) {
      if (!options.containsKey(langKey)) {
        continue;
      }
      final value = options[langKey];
      if (value == null) {
        options.remove(langKey);
      } else if (value is! String || value.trim().isEmpty) {
        throw ValidationError('Option "$langKey" must be a non-empty string.');
      } else {
        options[langKey] = value.trim();
      }
    }
    if (options.containsKey('lrcMode')) {
      final value = options['lrcMode'];
      if (value == null) {
        options.remove('lrcMode');
      } else if (value is! String || !_allowedLrcModes.contains(value.trim())) {
        throw const ValidationError(
          'Option "lrcMode" must be either "en-only" or "bilingual".',
        );
      } else {
        options['lrcMode'] = value.trim();
      }
    }
  }

  static int? parseOptionalRequestedByUserId(Map<String, Object?> payload) {
    if (!payload.containsKey('requestedByUserId') ||
        payload['requestedByUserId'] == null) {
      return null;
    }
    final raw = payload['requestedByUserId'];
    final int? parsed;
    if (raw is int) {
      parsed = raw;
    } else if (raw is String && raw.trim().isNotEmpty) {
      parsed = int.tryParse(raw.trim());
    } else {
      parsed = null;
    }
    if (parsed == null || parsed <= 0) {
      throw const ValidationError(
        'Field "requestedByUserId" must be a positive integer.',
      );
    }
    return parsed;
  }

  static String? parseOptionalNonBlankString(
    Map<String, Object?> payload,
    String key,
  ) {
    if (!payload.containsKey(key) || payload[key] == null) {
      return null;
    }
    final raw = payload[key];
    if (raw is! String || raw.trim().isEmpty) {
      throw ValidationError('Field "$key" must be a non-empty string.');
    }
    return raw.trim();
  }

  static Object? parseOptionalQualityProfileId(
    Map<String, Object?> payload,
    String key,
  ) {
    if (!payload.containsKey(key) || payload[key] == null) {
      return null;
    }
    final raw = payload[key];
    if (raw is int) {
      if (raw <= 0) {
        throw ValidationError('Field "$key" must be a positive integer.');
      }
      return raw;
    }
    if (raw is String && raw.trim().isNotEmpty) {
      return raw.trim();
    }
    throw ValidationError(
      'Field "$key" must be an integer or non-empty string.',
    );
  }

  static List<String> extractStringList(Object? raw) {
    if (raw is! List) {
      return const <String>[];
    }
    return <String>[
      for (final entry in raw)
        if (entry is String && entry.trim().isNotEmpty) entry.trim(),
    ];
  }

  static List<String> mergeTags(
    ServiceInstanceRecord instance,
    MediaRequestRecord request,
  ) {
    final result = <String>[];
    final seenLower = <String>{};
    void addAll(Iterable<String> labels) {
      for (final raw in labels) {
        final trimmed = raw.trim();
        if (trimmed.isEmpty) {
          continue;
        }
        if (seenLower.add(trimmed.toLowerCase())) {
          result.add(trimmed);
        }
      }
    }

    addAll(extractStringList(instance.extra['defaultTags']));
    addAll(extractStringList(request.options['tags']));
    if (request.options['translate'] == true) {
      addAll(const <String>['keigosub']);
    }
    return result;
  }

  static Map<String, Object?> parseOptionalExternalIds(
    Map<String, Object?> payload,
  ) {
    if (!payload.containsKey('externalIds') || payload['externalIds'] == null) {
      return const <String, Object?>{};
    }
    final raw = payload['externalIds'];
    if (raw is! Map) {
      throw const ValidationError('Field "externalIds" must be an object.');
    }
    final result = <String, Object?>{};
    for (final entry in raw.entries) {
      if (entry.key is! String || !allowedExternalIdKeys.contains(entry.key)) {
        continue;
      }
      final key = entry.key as String;
      final value = entry.value;
      if (value is int) {
        result[key] = value;
      } else if (value is String && value.trim().isNotEmpty) {
        result[key] = value.trim();
      }
    }
    return result;
  }

  static List<int>? parseOptionalSeasons(Map<String, Object?> payload) {
    if (!payload.containsKey('seasons') || payload['seasons'] == null) {
      return null;
    }
    final raw = payload['seasons'];
    if (raw is String && raw.trim().toLowerCase() == 'all') {
      return null;
    }
    if (raw is! List) {
      throw const ValidationError(
        'Field "seasons" must be "all" or an array of non-negative integers.',
      );
    }
    final unique = <int>{};
    for (final entry in raw) {
      if (entry is! int || entry < 0) {
        throw const ValidationError(
          'Field "seasons" entries must be non-negative integers.',
        );
      }
      unique.add(entry);
    }
    return unique.toList()..sort();
  }

  static String? parseOptionalMonitorType(Map<String, Object?> payload) {
    if (!payload.containsKey('monitorType') || payload['monitorType'] == null) {
      return null;
    }
    final raw = payload['monitorType'];
    if (raw is! String || !allowedMonitorTypes.contains(raw.trim())) {
      throw const ValidationError(
        'Field "monitorType" must be one of: all, future, missing_and_future, specific_seasons.',
      );
    }
    return raw.trim();
  }

  static int? extractNumericExternalId(
    Map<String, Object?> options,
    String key,
  ) {
    final nested = options['externalIds'];
    final raw = nested is Map && nested.containsKey(key)
        ? nested[key]
        : options[key];
    if (raw is int && raw > 0) {
      return raw;
    }
    if (raw is String) {
      final parsed = int.tryParse(raw.trim());
      if (parsed != null && parsed > 0) {
        return parsed;
      }
    }
    return null;
  }

  static String? extractStringExternalId(
    Map<String, Object?> options,
    String key,
  ) {
    final nested = options['externalIds'];
    final raw = nested is Map && nested.containsKey(key)
        ? nested[key]
        : options[key];
    if (raw is int) {
      return '$raw';
    }
    if (raw is String && raw.trim().isNotEmpty) {
      return raw.trim();
    }
    return null;
  }

  static List<int>? readRequestedSeasons(Map<String, Object?> options) {
    final raw = options['seasons'];
    if (raw is! List) {
      return null;
    }
    final unique = <int>{
      for (final entry in raw)
        if (entry is int && entry >= 0) entry,
    };
    if (unique.isEmpty) {
      return null;
    }
    return unique.toList()..sort();
  }

  static String? mapSonarrMonitorMode(
    String? monitorType, {
    required bool hasSpecificSeasons,
  }) => switch (monitorType) {
    'all' => 'all',
    'future' => 'future',
    'missing_and_future' => 'missing',
    'specific_seasons' => 'none',
    _ => hasSpecificSeasons ? 'none' : null,
  };

  static String? mapScryerMonitorType(
    String? monitorType, {
    required bool hasSpecificSeasons,
  }) => switch (monitorType) {
    'all' => 'ALL_EPISODES',
    'future' => 'FUTURE_EPISODES',
    'missing_and_future' => 'MISSING_AND_FUTURE_EPISODES',
    'specific_seasons' => 'ADVANCED',
    _ => hasSpecificSeasons ? 'ADVANCED' : null,
  };
}
