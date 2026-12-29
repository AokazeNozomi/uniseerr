import 'package:meta/meta.dart';
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Supported external manga/comics extension ecosystems loaded via `unisource`
/// inside `inkarr-runner`.
enum ExtensionEcosystem {
  aidoku('aidoku', '.aix'),
  paperback('paperback', '.zip'),
  mangayomi('mangayomi', '.js'),
  tachi('tachi', '.apk');

  const ExtensionEcosystem(this.wireValue, this.artifactExtension);

  final String wireValue;
  final String artifactExtension;

  /// Parses a wire-format ecosystem identifier, throwing [FormatException] on
  /// unknown values.
  static ExtensionEcosystem fromWireValue(String raw) {
    final normalized = raw.trim().toLowerCase();
    for (final ecosystem in ExtensionEcosystem.values) {
      if (ecosystem.wireValue == normalized) {
        return ecosystem;
      }
    }
    throw FormatException('Unknown ExtensionEcosystem: "$raw".');
  }
}

/// Configured external multi-ecosystem extension repository.
@immutable
final class ExtensionRepository {
  const ExtensionRepository({
    required this.id,
    required this.name,
    required this.ecosystem,
    required this.indexUrl,
    required this.enabled,
    this.lastSyncedAt,
    required this.createdAt,
  });

  final String id;
  final String name;
  final ExtensionEcosystem ecosystem;
  final String indexUrl;
  final bool enabled;
  final String? lastSyncedAt;
  final String createdAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'name': name,
    'ecosystem': ecosystem.wireValue,
    'indexUrl': indexUrl,
    'enabled': enabled,
    if (lastSyncedAt != null) 'lastSyncedAt': lastSyncedAt,
    'createdAt': createdAt,
  };
}

/// Discovered or installed extension governed by the SHA-256 TrustGate.
@immutable
final class InstalledExtension {
  const InstalledExtension({
    required this.id,
    required this.repoId,
    required this.ecosystem,
    required this.name,
    required this.version,
    required this.downloadUrl,
    required this.sha256,
    this.approvedSha256,
    required this.status,
    required this.languages,
    required this.contentRating,
    this.apiFamily,
    this.allowedHosts = const <String>[],
    required this.settings,
    this.artifactPath,
    required this.updatedAt,
  });

  final String id;
  final String repoId;
  final ExtensionEcosystem ecosystem;
  final String name;
  final String version;
  final String downloadUrl;
  final String sha256;
  final String? approvedSha256;
  final ExtensionStatus status;
  final List<String> languages;
  final String contentRating;
  final String? apiFamily;
  final List<String> allowedHosts;
  final Map<String, Object?> settings;
  final String? artifactPath;
  final String updatedAt;

  /// Returns `true` only when approved with a non-empty digest matching the
  /// current manifest digest.
  bool get isApprovedAndMatched =>
      status == ExtensionStatus.approved &&
      approvedSha256 != null &&
      approvedSha256!.isNotEmpty &&
      approvedSha256 == sha256;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'repoId': repoId,
    'ecosystem': ecosystem.wireValue,
    'name': name,
    'version': version,
    'downloadUrl': downloadUrl,
    'sha256': sha256,
    if (approvedSha256 != null) 'approvedSha256': approvedSha256,
    'status': status.wireValue,
    'languages': languages,
    'contentRating': contentRating,
    if (apiFamily != null) 'apiFamily': apiFamily,
    'allowedHosts': allowedHosts,
    'settings': redactSecretSettings(settings),
    'installed': artifactPath != null && artifactPath!.isNotEmpty,
    'updatedAt': updatedAt,
  };
}

/// Promoted manga, comic, or doujinshi library record.
@immutable
final class MangaWorkRecord {
  const MangaWorkRecord({
    required this.externalId,
    required this.providerId,
    required this.canonicalIds,
    required this.title,
    this.subtitle,
    required this.authors,
    required this.artists,
    required this.tags,
    this.language,
    required this.isAdult,
    required this.relativePath,
    required this.pageCount,
    required this.chapterCount,
    this.komgaBookId,
    this.komgaSeriesId,
    this.hydratedSource,
    this.hydratedExternalId,
    this.coverRef,
    required this.updatedAt,
  });

  final String externalId;
  final String providerId;
  final Map<String, String> canonicalIds;
  final String title;
  final String? subtitle;
  final List<String> authors;
  final List<String> artists;
  final List<String> tags;
  final String? language;
  final bool isAdult;
  final String relativePath;
  final int pageCount;
  final int chapterCount;
  final String? komgaBookId;
  final String? komgaSeriesId;
  final String? hydratedSource;
  final String? hydratedExternalId;
  final String? coverRef;
  final String updatedAt;

  MangaWorkRecord copyWith({
    Map<String, String>? canonicalIds,
    String? title,
    String? subtitle,
    List<String>? authors,
    List<String>? artists,
    List<String>? tags,
    String? language,
    bool? isAdult,
    String? relativePath,
    int? pageCount,
    int? chapterCount,
    String? komgaBookId,
    String? komgaSeriesId,
    String? hydratedSource,
    String? hydratedExternalId,
    String? coverRef,
    String? updatedAt,
  }) => MangaWorkRecord(
    externalId: externalId,
    providerId: providerId,
    canonicalIds: canonicalIds ?? this.canonicalIds,
    title: title ?? this.title,
    subtitle: subtitle ?? this.subtitle,
    authors: authors ?? this.authors,
    artists: artists ?? this.artists,
    tags: tags ?? this.tags,
    language: language ?? this.language,
    isAdult: isAdult ?? this.isAdult,
    relativePath: relativePath ?? this.relativePath,
    pageCount: pageCount ?? this.pageCount,
    chapterCount: chapterCount ?? this.chapterCount,
    komgaBookId: komgaBookId ?? this.komgaBookId,
    komgaSeriesId: komgaSeriesId ?? this.komgaSeriesId,
    hydratedSource: hydratedSource ?? this.hydratedSource,
    hydratedExternalId: hydratedExternalId ?? this.hydratedExternalId,
    coverRef: coverRef ?? this.coverRef,
    updatedAt: updatedAt ?? this.updatedAt,
  );

  /// Converts this record to the Fulfillment Protocol v1 library DTO.
  FulfillmentLibraryItem toFulfillmentLibraryItem({
    Map<String, Object?> extraCapabilitiesState = const <String, Object?>{},
  }) {
    final mergedCanonicalIds = <String, String>{
      providerId: externalId,
      ...canonicalIds,
    };
    final mediaServerHint = komgaSeriesId != null && komgaSeriesId!.isNotEmpty
        ? 'komga:series:$komgaSeriesId'
        : (komgaBookId != null && komgaBookId!.isNotEmpty
              ? 'komga:book:$komgaBookId'
              : 'komga');
    final baseCoverUrl =
        '/api/v1/library/${Uri.encodeComponent(externalId)}/cover'
        '?providerId=${Uri.encodeComponent(providerId)}';
    final resolvedCoverUrl = (coverRef != null && coverRef!.isNotEmpty)
        ? '$baseCoverUrl&ref=${Uri.encodeComponent(coverRef!)}'
        : baseCoverUrl;
    return FulfillmentLibraryItem(
      externalId: externalId,
      providerId: providerId,
      canonicalIds: mergedCanonicalIds,
      title: title,
      subtitle: subtitle,
      isAdult: isAdult,
      mediaServerHint: mediaServerHint,
      coverRef: coverRef,
      coverUrl: resolvedCoverUrl,
      capabilitiesState: <String, Object?>{
        'hasComicInfo': true,
        'format': 'cbz',
        'authors': authors,
        'artists': artists,
        'tags': tags,
        if (language != null) 'language': language,
        'relativePath': relativePath,
        'pageCount': pageCount,
        'chapterCount': chapterCount,
        if (komgaBookId != null) 'komgaBookId': komgaBookId,
        if (komgaSeriesId != null) 'komgaSeriesId': komgaSeriesId,
        if (hydratedSource != null) 'hydratedSource': hydratedSource,
        if (hydratedExternalId != null)
          'hydratedExternalId': hydratedExternalId,
        ...extraCapabilitiesState,
      },
      updatedAt: updatedAt,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'externalId': externalId,
    'providerId': providerId,
    'canonicalIds': canonicalIds,
    'title': title,
    if (subtitle != null) 'subtitle': subtitle,
    'authors': authors,
    'artists': artists,
    'tags': tags,
    if (language != null) 'language': language,
    'isAdult': isAdult,
    'relativePath': relativePath,
    'pageCount': pageCount,
    'chapterCount': chapterCount,
    if (komgaBookId != null) 'komgaBookId': komgaBookId,
    if (komgaSeriesId != null) 'komgaSeriesId': komgaSeriesId,
    if (hydratedSource != null) 'hydratedSource': hydratedSource,
    if (hydratedExternalId != null) 'hydratedExternalId': hydratedExternalId,
    if (coverRef != null) 'coverRef': coverRef,
    'updatedAt': updatedAt,
  };
}

/// Converts a dynamic-keyed decoded JSON map into a `Map<String, Object?>`,
/// skipping any non-string keys.
Map<String, Object?> stringKeyMap(Map<Object?, Object?> raw) =>
    <String, Object?>{
      for (final entry in raw.entries)
        if (entry.key is String) entry.key as String: entry.value,
    };
