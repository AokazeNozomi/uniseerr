import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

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
  const CanonicalMediaId({
    required this.mediaType,
    required this.providerId,
    required this.externalId,
  });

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
    final isAdult = rawIsAdult is bool
        ? rawIsAdult
        : contentRating == ContentRating.adult;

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
  }) : creators = List<String>.unmodifiable(creators),
       tags = List<String>.unmodifiable(tags),
       metrics = Map<String, Object?>.unmodifiable(metrics),
       previewRefs = List<String>.unmodifiable(previewRefs),
       externalIds = Map<String, Object?>.unmodifiable(externalIds);

  factory CatalogDetail.fromJson(Map<String, Object?> json) {
    final summary = CatalogItem.fromJson(json);
    final rawUnitCount = json['unitCount'];
    final rawRuntimeMinutes = json['runtimeMinutes'];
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

  /// Returns a copy with updated library/request overlay fields.
  CatalogDetail copyWith({String? libraryStatus, String? requestStatus}) {
    return CatalogDetail(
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
      libraryStatus: libraryStatus ?? this.libraryStatus,
      requestStatus: requestStatus ?? this.requestStatus,
      previewRefs: previewRefs,
      audioPreviewRef: audioPreviewRef,
      unitCount: unitCount,
      status: status,
      runtimeMinutes: runtimeMinutes,
      externalIds: externalIds,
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
    'previewRefs': previewRefs,
    if (audioPreviewRef != null) 'audioPreviewRef': audioPreviewRef,
    if (unitCount != null) 'unitCount': unitCount,
    if (status != null) 'status': status,
    if (runtimeMinutes != null) 'runtimeMinutes': runtimeMinutes,
    'externalIds': externalIds,
  };
}

/// Single authoritative policy governing adult content visibility across
/// UniSeerr.
final class AdultPolicy {
  const AdultPolicy._();

  static const Set<String> _adultRatings = <String>{
    'adult',
    'nsfw',
    'r18',
    '18+',
    'rx',
    'erotica',
    'explicit',
  };

  /// Returns `true` only when both the server setting and the user preference
  /// permit adult content.
  static bool effectiveAllowAdult({
    required bool serverAllowAdult,
    required bool userAllowAdult,
  }) => serverAllowAdult && userAllowAdult;

  /// Returns `true` when the item may be shown under the effective policy.
  static bool canView({
    required bool isAdult,
    required bool serverAllowAdult,
    required bool userAllowAdult,
  }) =>
      !isAdult ||
      effectiveAllowAdult(
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: userAllowAdult,
      );

  /// Returns the cache partition scope separating adult and SFW responses.
  static String cacheScope({
    required bool serverAllowAdult,
    required bool userAllowAdult,
  }) =>
      effectiveAllowAdult(
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: userAllowAdult,
      )
      ? 'adult'
      : 'sfw';

  /// Classifies raw provider rating labels as adult.
  static bool isAdultRating(String? rawRating) {
    if (rawRating == null) {
      return false;
    }
    final normalized = rawRating.trim().toLowerCase();
    if (normalized.isEmpty) {
      return false;
    }
    if (_adultRatings.contains(normalized)) {
      return true;
    }
    final compact = normalized.replaceAll('-', '').replaceAll(' ', '');
    return compact == 'r18';
  }
}

const Set<String> _reservedInternalSuffixes = <String>{
  '.local',
  '.internal',
  '.home.arpa',
  '.localhost',
};

/// Strictly validates that [rawUrl] is a public HTTP(S) URL suitable for
/// outbound cover fetches, OIDC discovery, or webhook delivery.
///
/// Rejects everything blocked by [validatePublicHttpUrl] (non-HTTP(S) schemes,
/// `http` when [httpsOnly] is `true`, userinfo, backslashes, control
/// characters, and non-public IP literals) plus single-label hostnames and
/// reserved internal domains (`localhost`, `.local`, `.internal`, `.home.arpa`).
Uri? validateStrictPublicHttpUrl(String rawUrl, {bool httpsOnly = false}) {
  final validated = validatePublicHttpUrl(rawUrl, httpsOnly: httpsOnly);
  if (validated == null) {
    return null;
  }
  final host = validated.host.toLowerCase();
  if (parseIpAddress(host) != null) {
    return validated;
  }
  if (!host.contains('.')) {
    return null;
  }
  if (host == 'localhost') {
    return null;
  }
  for (final suffix in _reservedInternalSuffixes) {
    if (host.endsWith(suffix)) {
      return null;
    }
  }
  return validated;
}

/// Detects canonical raster image MIME types from magic bytes.
///
/// Supports JPEG, PNG, WebP, GIF, and BMP. Returns `null` for SVG, HTML, text,
/// or unrecognized byte sequences.
String? detectRasterImage(Uint8List bytes) {
  if (bytes.length >= 3 &&
      bytes[0] == 0xff &&
      bytes[1] == 0xd8 &&
      bytes[2] == 0xff) {
    return 'image/jpeg';
  }
  if (bytes.length >= 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4e &&
      bytes[3] == 0x47 &&
      bytes[4] == 0x0d &&
      bytes[5] == 0x0a &&
      bytes[6] == 0x1a &&
      bytes[7] == 0x0a) {
    return 'image/png';
  }
  if (bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50) {
    return 'image/webp';
  }
  if (bytes.length >= 6 &&
      bytes[0] == 0x47 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x38 &&
      (bytes[4] == 0x37 || bytes[4] == 0x39) &&
      bytes[5] == 0x61) {
    return 'image/gif';
  }
  if (bytes.length >= 6 && bytes[0] == 0x42 && bytes[1] == 0x4d) {
    return 'image/bmp';
  }
  return null;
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
