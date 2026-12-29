import 'package:meta/meta.dart';

import 'adult_policy.dart';

/// Unified media categories supported by UniSeerr.
enum MediaType {
  movie('movie'),
  tv('tv'),
  anime('anime'),
  manga('manga'),
  audio('audio');

  const MediaType(this.wireValue);

  final String wireValue;

  /// Parses a wire value into a [MediaType], returning `null` if unrecognized.
  static MediaType? tryParse(String? rawValue) {
    if (rawValue == null) {
      return null;
    }
    final normalized = rawValue.trim().toLowerCase();
    for (final value in MediaType.values) {
      if (value.wireValue == normalized) {
        return value;
      }
    }
    return null;
  }

  /// Parses a wire value into a [MediaType], throwing [FormatException] if
  /// unrecognized.
  static MediaType parse(String rawValue) {
    final parsed = tryParse(rawValue);
    if (parsed == null) {
      throw FormatException('Unknown media type "$rawValue".');
    }
    return parsed;
  }
}

/// Normalized content rating classification across all metadata providers.
enum ContentRating {
  safe('safe'),
  suggestive('suggestive'),
  adult('adult'),
  unknown('unknown');

  const ContentRating(this.wireValue);

  final String wireValue;

  /// Parses a wire value into a [ContentRating], defaulting to [unknown].
  static ContentRating parseOrUnknown(String? rawValue) {
    if (rawValue == null) {
      return ContentRating.unknown;
    }
    final normalized = rawValue.trim().toLowerCase();
    for (final value in ContentRating.values) {
      if (value.wireValue == normalized) {
        return value;
      }
    }
    if (AdultPolicy.isAdultRating(normalized)) {
      return ContentRating.adult;
    }
    return ContentRating.unknown;
  }
}

/// Collision-free canonical identifier scoped by media type, provider, and
/// provider-specific external identifier.
@immutable
final class CanonicalMediaId {
  CanonicalMediaId({
    required this.mediaType,
    required String providerId,
    required this.externalId,
  }) : providerId = providerId.trim().toLowerCase();

  factory CanonicalMediaId.fromJson(Map<String, Object?> json) {
    final rawMediaType = json['mediaType'];
    final rawProviderId = json['providerId'];
    final rawExternalId = json['externalId'];
    if (rawMediaType is! String || rawMediaType.trim().isEmpty) {
      throw const FormatException(
        'CanonicalMediaId requires non-empty string mediaType.',
      );
    }
    if (rawProviderId is! String || rawProviderId.trim().isEmpty) {
      throw const FormatException(
        'CanonicalMediaId requires non-empty string providerId.',
      );
    }
    if (rawExternalId is! String || rawExternalId.trim().isEmpty) {
      throw const FormatException(
        'CanonicalMediaId requires non-empty string externalId.',
      );
    }
    return CanonicalMediaId(
      mediaType: MediaType.parse(rawMediaType),
      providerId: rawProviderId.trim().toLowerCase(),
      externalId: rawExternalId.trim(),
    );
  }

  /// Parses a canonical key (`mediaType:providerId:externalId`), returning
  /// `null` if malformed.
  static CanonicalMediaId? tryParse(String rawKey) {
    final firstColon = rawKey.indexOf(':');
    if (firstColon <= 0) {
      return null;
    }
    final secondColon = rawKey.indexOf(':', firstColon + 1);
    if (secondColon <= firstColon + 1 || secondColon >= rawKey.length - 1) {
      return null;
    }
    final mediaType = MediaType.tryParse(rawKey.substring(0, firstColon));
    if (mediaType == null) {
      return null;
    }
    final providerId = rawKey
        .substring(firstColon + 1, secondColon)
        .trim()
        .toLowerCase();
    final externalId = rawKey.substring(secondColon + 1).trim();
    if (providerId.isEmpty || externalId.isEmpty) {
      return null;
    }
    return CanonicalMediaId(
      mediaType: mediaType,
      providerId: providerId,
      externalId: externalId,
    );
  }

  final MediaType mediaType;
  final String providerId;
  final String externalId;

  /// Canonical collision-free composite key.
  String get key => '${mediaType.wireValue}:$providerId:$externalId';

  Map<String, Object?> toJson() => <String, Object?>{
    'mediaType': mediaType.wireValue,
    'providerId': providerId,
    'externalId': externalId,
    'key': key,
  };

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is CanonicalMediaId &&
        other.mediaType == mediaType &&
        other.providerId == providerId &&
        other.externalId == externalId;
  }

  @override
  int get hashCode => Object.hash(mediaType, providerId, externalId);

  @override
  String toString() => key;
}

/// Unified discovery summary returned across TMDB, AniList, provider, Inkarr,
/// and Phonarr.
@immutable
final class CatalogItem {
  CatalogItem({
    required this.id,
    required this.title,
    this.subtitle,
    this.overview,
    List<String> creators = const <String>[],
    List<String> tags = const <String>[],
    this.language,
    required this.contentRating,
    required this.isAdult,
    this.coverRef,
    this.canonicalUrl,
    this.releaseDate,
    Map<String, Object?> metrics = const <String, Object?>{},
    this.libraryStatus,
    this.requestStatus,
  }) : creators = List<String>.unmodifiable(creators),
       tags = List<String>.unmodifiable(tags),
       metrics = Map<String, Object?>.unmodifiable(metrics);

  factory CatalogItem.fromJson(Map<String, Object?> json) {
    final rawId = json['id'];
    final CanonicalMediaId id;
    if (rawId is Map<String, Object?>) {
      id = CanonicalMediaId.fromJson(rawId);
    } else if (rawId is Map) {
      id = CanonicalMediaId.fromJson(Map<String, Object?>.from(rawId));
    } else {
      id = CanonicalMediaId.fromJson(json);
    }
    final title = _requireNonEmptyString(json, 'title');
    final rawIsAdult = json['isAdult'];
    final contentRating = ContentRating.parseOrUnknown(
      _optionalString(json['contentRating']),
    );
    final isAdult = rawIsAdult == true || contentRating == ContentRating.adult;

    return CatalogItem(
      id: id,
      title: title,
      subtitle: _optionalString(json['subtitle']),
      overview: _optionalString(json['overview']),
      creators: _stringList(json['creators']),
      tags: _stringList(json['tags']),
      language: _optionalString(json['language']),
      contentRating: contentRating,
      isAdult: isAdult,
      coverRef: _optionalString(json['coverRef']),
      canonicalUrl: _optionalString(json['canonicalUrl']),
      releaseDate: _optionalString(json['releaseDate']),
      metrics: _objectMap(json['metrics']),
      libraryStatus: _optionalString(json['libraryStatus']),
      requestStatus: _optionalString(json['requestStatus']),
    );
  }

  final CanonicalMediaId id;
  final String title;
  final String? subtitle;
  final String? overview;
  final List<String> creators;
  final List<String> tags;
  final String? language;
  final ContentRating contentRating;
  final bool isAdult;
  final String? coverRef;
  final String? canonicalUrl;
  final String? releaseDate;
  final Map<String, Object?> metrics;
  final String? libraryStatus;
  final String? requestStatus;

  /// Returns a copy with updated library/request overlay fields or metadata.
  CatalogItem copyWith({
    String? libraryStatus,
    String? requestStatus,
    String? coverRef,
    String? overview,
  }) {
    return CatalogItem(
      id: id,
      title: title,
      subtitle: subtitle,
      overview: overview ?? this.overview,
      creators: creators,
      tags: tags,
      language: language,
      contentRating: contentRating,
      isAdult: isAdult,
      coverRef: coverRef ?? this.coverRef,
      canonicalUrl: canonicalUrl,
      releaseDate: releaseDate,
      metrics: metrics,
      libraryStatus: libraryStatus ?? this.libraryStatus,
      requestStatus: requestStatus ?? this.requestStatus,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id.toJson(),
    'title': title,
    if (subtitle != null) 'subtitle': subtitle,
    if (overview != null) 'overview': overview,
    'creators': creators,
    'tags': tags,
    if (language != null) 'language': language,
    'contentRating': contentRating.wireValue,
    'isAdult': isAdult,
    if (coverRef != null) 'coverRef': coverRef,
    if (canonicalUrl != null) 'canonicalUrl': canonicalUrl,
    if (releaseDate != null) 'releaseDate': releaseDate,
    'metrics': metrics,
    if (libraryStatus != null) 'libraryStatus': libraryStatus,
    if (requestStatus != null) 'requestStatus': requestStatus,
  };
}

/// Season summary attached to a TV or anime [CatalogDetail].
@immutable
final class CatalogSeason {
  const CatalogSeason({
    required this.seasonNumber,
    required this.name,
    this.episodeCount = 0,
    this.airDate,
  });

  factory CatalogSeason.fromJson(Map<String, Object?> json) {
    final rawSeasonNumber = json['seasonNumber'];
    if (rawSeasonNumber is! int) {
      throw const FormatException(
        'CatalogSeason requires integer seasonNumber.',
      );
    }
    final name = _optionalString(json['name']) ?? 'Season $rawSeasonNumber';
    final rawEpisodeCount = json['episodeCount'];
    return CatalogSeason(
      seasonNumber: rawSeasonNumber,
      name: name,
      episodeCount: rawEpisodeCount is int ? rawEpisodeCount : 0,
      airDate: _optionalString(json['airDate']),
    );
  }

  final int seasonNumber;
  final String name;
  final int episodeCount;
  final String? airDate;

  Map<String, Object?> toJson() => <String, Object?>{
    'seasonNumber': seasonNumber,
    'name': name,
    'episodeCount': episodeCount,
    if (airDate != null) 'airDate': airDate,
  };
}

/// Full unified catalog detail including preview media and release metadata.
@immutable
final class CatalogDetail {
  CatalogDetail({
    required this.id,
    required this.title,
    this.subtitle,
    this.overview,
    List<String> creators = const <String>[],
    List<String> tags = const <String>[],
    this.language,
    required this.contentRating,
    required this.isAdult,
    this.coverRef,
    this.canonicalUrl,
    this.releaseDate,
    Map<String, Object?> metrics = const <String, Object?>{},
    this.libraryStatus,
    this.requestStatus,
    List<String> previewRefs = const <String>[],
    this.audioPreviewRef,
    this.unitCount,
    this.status,
    this.runtimeMinutes,
    Map<String, Object?> externalIds = const <String, Object?>{},
    List<CatalogSeason> seasons = const <CatalogSeason>[],
  }) : creators = List<String>.unmodifiable(creators),
       tags = List<String>.unmodifiable(tags),
       metrics = Map<String, Object?>.unmodifiable(metrics),
       previewRefs = List<String>.unmodifiable(previewRefs),
       externalIds = Map<String, Object?>.unmodifiable(externalIds),
       seasons = List<CatalogSeason>.unmodifiable(seasons);

  factory CatalogDetail.fromJson(Map<String, Object?> json) {
    final summary = CatalogItem.fromJson(json);
    final rawUnitCount = json['unitCount'];
    final rawRuntimeMinutes = json['runtimeMinutes'];
    final rawSeasons = json['seasons'];
    final parsedSeasons = <CatalogSeason>[
      if (rawSeasons is List)
        for (final entry in rawSeasons)
          if (entry is Map)
            CatalogSeason.fromJson(Map<String, Object?>.from(entry)),
    ];
    return CatalogDetail(
      id: summary.id,
      title: summary.title,
      subtitle: summary.subtitle,
      overview: summary.overview,
      creators: summary.creators,
      tags: summary.tags,
      language: summary.language,
      contentRating: summary.contentRating,
      isAdult: summary.isAdult,
      coverRef: summary.coverRef,
      canonicalUrl: summary.canonicalUrl,
      releaseDate: summary.releaseDate,
      metrics: summary.metrics,
      libraryStatus: summary.libraryStatus,
      requestStatus: summary.requestStatus,
      previewRefs: _stringList(json['previewRefs']),
      audioPreviewRef: _optionalString(json['audioPreviewRef']),
      unitCount: rawUnitCount is int ? rawUnitCount : null,
      status: _optionalString(json['status']),
      runtimeMinutes: rawRuntimeMinutes is int ? rawRuntimeMinutes : null,
      externalIds: _objectMap(json['externalIds']),
      seasons: parsedSeasons,
    );
  }

  final CanonicalMediaId id;
  final String title;
  final String? subtitle;
  final String? overview;
  final List<String> creators;
  final List<String> tags;
  final String? language;
  final ContentRating contentRating;
  final bool isAdult;
  final String? coverRef;
  final String? canonicalUrl;
  final String? releaseDate;
  final Map<String, Object?> metrics;
  final String? libraryStatus;
  final String? requestStatus;
  final List<String> previewRefs;
  final String? audioPreviewRef;
  final int? unitCount;
  final String? status;
  final int? runtimeMinutes;
  final Map<String, Object?> externalIds;
  final List<CatalogSeason> seasons;

  /// Converts this detail object into a summary [CatalogItem].
  CatalogItem toSummary() => CatalogItem(
    id: id,
    title: title,
    subtitle: subtitle,
    overview: overview,
    creators: creators,
    tags: tags,
    language: language,
    contentRating: contentRating,
    isAdult: isAdult,
    coverRef: coverRef,
    canonicalUrl: canonicalUrl,
    releaseDate: releaseDate,
    metrics: metrics,
    libraryStatus: libraryStatus,
    requestStatus: requestStatus,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id.toJson(),
    'title': title,
    if (subtitle != null) 'subtitle': subtitle,
    if (overview != null) 'overview': overview,
    'creators': creators,
    'tags': tags,
    if (language != null) 'language': language,
    'contentRating': contentRating.wireValue,
    'isAdult': isAdult,
    if (coverRef != null) 'coverRef': coverRef,
    if (canonicalUrl != null) 'canonicalUrl': canonicalUrl,
    if (releaseDate != null) 'releaseDate': releaseDate,
    'metrics': metrics,
    if (libraryStatus != null) 'libraryStatus': libraryStatus,
    if (requestStatus != null) 'requestStatus': requestStatus,
    'previewRefs': previewRefs,
    if (audioPreviewRef != null) 'audioPreviewRef': audioPreviewRef,
    if (unitCount != null) 'unitCount': unitCount,
    if (status != null) 'status': status,
    if (runtimeMinutes != null) 'runtimeMinutes': runtimeMinutes,
    'externalIds': externalIds,
    if (seasons.isNotEmpty)
      'seasons': <Map<String, Object?>>[
        for (final season in seasons) season.toJson(),
      ],
  };
}

String _requireNonEmptyString(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! String || value.trim().isEmpty) {
    throw FormatException('Expected non-empty string for "$key".');
  }
  return value.trim();
}

String? _optionalString(Object? value) {
  if (value is String && value.trim().isNotEmpty) {
    return value.trim();
  }
  return null;
}

List<String> _stringList(Object? value) {
  if (value is! List) {
    return const <String>[];
  }
  return <String>[
    for (final entry in value)
      if (entry is String && entry.trim().isNotEmpty) entry.trim(),
  ];
}

Map<String, Object?> _objectMap(Object? value) {
  if (value is Map<String, Object?>) {
    return value;
  }
  if (value is Map) {
    return <String, Object?>{
      for (final entry in value.entries)
        if (entry.key is String) entry.key as String: entry.value,
    };
  }
  return const <String, Object?>{};
}
