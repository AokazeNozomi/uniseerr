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

/// Allowed values (in days) for the `chapterMonitorIntervalDays` runtime setting.
const Set<int> allowedChapterMonitorIntervalDays = <int>{0, 3, 7, 14, 30};

/// Default cadence (in days) for background ongoing-manga chapter checks.
const int defaultChapterMonitorIntervalDays = 7;

/// Parses `chapterMonitorIntervalDays` from a raw string setting, defaulting to
/// [defaultChapterMonitorIntervalDays] when unset or unrecognized.
int parseChapterMonitorIntervalDays(String? raw) {
  final trimmed = raw?.trim();
  if (trimmed == null || trimmed.isEmpty) {
    return defaultChapterMonitorIntervalDays;
  }
  final parsed = int.tryParse(trimmed);
  if (parsed == null || !allowedChapterMonitorIntervalDays.contains(parsed)) {
    return defaultChapterMonitorIntervalDays;
  }
  return parsed;
}

/// Normalizes a numeric chapter number into a stable dedup key (e.g. `1.0` ->
/// `num:1`, `12.5` -> `num:12.5`).
String normalizeChapterNumberKey(num chapterNumber) {
  final asDouble = chapterNumber.toDouble();
  if (!asDouble.isFinite) {
    return 'num:$chapterNumber';
  }
  if (asDouble == asDouble.truncateToDouble()) {
    return 'num:${asDouble.toInt()}';
  }
  var formatted = asDouble.toString();
  if (formatted.contains('.')) {
    while (formatted.endsWith('0')) {
      formatted = formatted.substring(0, formatted.length - 1);
    }
    if (formatted.endsWith('.')) {
      formatted = formatted.substring(0, formatted.length - 1);
    }
  }
  return 'num:$formatted';
}

/// Extracts a normalized lowercase publication status (such as `ongoing`,
/// `completed`, or `cancelled`) from extension item detail/context metadata.
String? extractSeriesStatusFromDetail(
  FulfillmentCatalogDetail detail,
  Map<String, Object?> context,
) {
  for (final source in <Map<String, Object?>>[context, detail.metrics]) {
    for (final key in const <String>[
      'status',
      'seriesStatus',
      'publicationStatus',
    ]) {
      final raw = source[key];
      if (raw is String && raw.trim().isNotEmpty) {
        return raw.trim().toLowerCase();
      }
    }
  }
  for (final tag in detail.tags) {
    final normalized = tag.trim().toLowerCase();
    if (normalized == 'completed' ||
        normalized == 'cancelled' ||
        normalized == 'canceled' ||
        normalized == 'finished') {
      return normalized;
    }
    if (normalized.startsWith('status:')) {
      final suffix = normalized.substring('status:'.length).trim();
      if (suffix.isNotEmpty) {
        return suffix;
      }
    }
  }
  return null;
}

/// Returns `true` when [status] indicates a finished or cancelled series that
/// should stop automatic ongoing chapter monitoring.
bool isTerminalSeriesStatus(String? status) {
  if (status == null) {
    return false;
  }
  switch (status.trim().toLowerCase()) {
    case 'completed':
    case 'cancelled':
    case 'canceled':
    case 'finished':
      return true;
    default:
      return false;
  }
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
    this.monitored = false,
    this.seriesStatus,
    this.lastChapterCheckAt,
    this.nextChapterCheckAt,
    this.consecutiveNoUpdateChecks = 0,
    this.downloadedChapterIds = const <String>[],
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
  final bool monitored;
  final String? seriesStatus;
  final String? lastChapterCheckAt;
  final String? nextChapterCheckAt;
  final int consecutiveNoUpdateChecks;
  final List<String> downloadedChapterIds;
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
    bool? monitored,
    String? seriesStatus,
    String? lastChapterCheckAt,
    String? nextChapterCheckAt,
    int? consecutiveNoUpdateChecks,
    List<String>? downloadedChapterIds,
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
    monitored: monitored ?? this.monitored,
    seriesStatus: seriesStatus ?? this.seriesStatus,
    lastChapterCheckAt: lastChapterCheckAt ?? this.lastChapterCheckAt,
    nextChapterCheckAt: nextChapterCheckAt ?? this.nextChapterCheckAt,
    consecutiveNoUpdateChecks:
        consecutiveNoUpdateChecks ?? this.consecutiveNoUpdateChecks,
    downloadedChapterIds: downloadedChapterIds ?? this.downloadedChapterIds,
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
        'monitored': monitored,
        if (seriesStatus != null) 'seriesStatus': seriesStatus,
        if (lastChapterCheckAt != null)
          'lastChapterCheckAt': lastChapterCheckAt,
        if (nextChapterCheckAt != null)
          'nextChapterCheckAt': nextChapterCheckAt,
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
    'monitored': monitored,
    if (seriesStatus != null) 'seriesStatus': seriesStatus,
    if (lastChapterCheckAt != null) 'lastChapterCheckAt': lastChapterCheckAt,
    if (nextChapterCheckAt != null) 'nextChapterCheckAt': nextChapterCheckAt,
    'consecutiveNoUpdateChecks': consecutiveNoUpdateChecks,
    'downloadedChapterIds': downloadedChapterIds,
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
