import 'package:meta/meta.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'inkarr_models.dart';

/// Validates, trims, lowercases, strips trailing dots, deduplicates, and sorts
/// declared extension hosts via [canonicalizeAllowedHosts].
///
/// Returns an empty list when [rawHosts] is empty or contains only blank
/// entries. Throws [ValidationError] on invalid entries (including
/// single-label domains, bare wildcards, reserved internal domains, leading
/// dots, or non-public IP literals).
List<String> normalizeDeclaredHosts(List<String> rawHosts) {
  final hasNonBlank = rawHosts.any((entry) => entry.trim().isNotEmpty);
  if (!hasNonBlank) {
    return const <String>[];
  }
  return canonicalizeAllowedHosts(rawHosts);
}

/// Extension entry parsed from a multi-ecosystem repository index by
/// `inkarr-runner`.
@immutable
final class RunnerCatalogEntry {
  const RunnerCatalogEntry({
    required this.id,
    required this.ecosystem,
    required this.name,
    required this.version,
    required this.downloadUrl,
    this.sha256 = '',
    this.languages = const <String>[],
    this.contentRating = 'unknown',
    this.apiFamily,
    this.allowedHosts = const <String>[],
  });

  factory RunnerCatalogEntry.fromJson(
    Map<String, Object?> json, {
    required ExtensionEcosystem defaultEcosystem,
  }) {
    final id = json['id'];
    final name = json['name'];
    final version = json['version'];
    final downloadUrl = json['downloadUrl'] ?? json['download_url'];
    if (id is! String ||
        name is! String ||
        version is! String ||
        downloadUrl is! String) {
      throw const FormatException(
        'Catalog entry requires id, name, version, and downloadUrl strings.',
      );
    }
    final rawEcosystem = json['ecosystem'];
    final ecosystem = rawEcosystem is String && rawEcosystem.trim().isNotEmpty
        ? ExtensionEcosystem.fromWireValue(rawEcosystem)
        : defaultEcosystem;
    final rawSha = json['sha256'];
    final rawLanguages = json['languages'];
    final languages = rawLanguages is List
        ? rawLanguages.whereType<String>().toList(growable: false)
        : const <String>[];
    final rawRating = json['contentRating'] ?? json['content_rating'];
    final rawApiFamily = json['apiFamily'] ?? json['api_family'];
    final rawAllowedHosts =
        json['allowedHosts'] ?? json['allowed_hosts'] ?? json['hosts'];
    final List<String> allowedHosts;
    if (rawAllowedHosts == null) {
      allowedHosts = const <String>[];
    } else if (rawAllowedHosts is! List) {
      throw const FormatException(
        'Catalog entry allowedHosts must be a list of strings.',
      );
    } else {
      final hostStrings = <String>[];
      for (final item in rawAllowedHosts) {
        if (item is! String) {
          throw const FormatException(
            'Catalog entry allowedHosts entries must be strings.',
          );
        }
        hostStrings.add(item);
      }
      try {
        allowedHosts = normalizeDeclaredHosts(hostStrings);
      } on ValidationError catch (error) {
        throw FormatException(error.message);
      }
    }
    return RunnerCatalogEntry(
      id: id.trim(),
      ecosystem: ecosystem,
      name: name.trim(),
      version: version.trim(),
      downloadUrl: downloadUrl.trim(),
      sha256: rawSha is String ? rawSha.trim().toLowerCase() : '',
      languages: languages,
      contentRating: rawRating is String && rawRating.trim().isNotEmpty
          ? rawRating.trim()
          : 'unknown',
      apiFamily: rawApiFamily is String && rawApiFamily.trim().isNotEmpty
          ? rawApiFamily.trim()
          : null,
      allowedHosts: allowedHosts,
    );
  }

  final String id;
  final ExtensionEcosystem ecosystem;
  final String name;
  final String version;
  final String downloadUrl;
  final String sha256;
  final List<String> languages;
  final String contentRating;
  final String? apiFamily;
  final List<String> allowedHosts;
}

/// Chapter descriptor returned by `inkarr-runner` for a manga item.
@immutable
final class RunnerChapterEntry {
  const RunnerChapterEntry({
    required this.chapterId,
    required this.sourceOrder,
    this.title,
    this.chapterNumber,
    this.volumeNumber,
    this.language,
    this.scanlators = const <String>[],
    this.url,
    this.context = const <String, Object?>{},
  });

  factory RunnerChapterEntry.fromJson(Map<String, Object?> json) {
    final chapterId = json['chapterId'] ?? json['unitId'] ?? json['id'];
    if (chapterId is! String || chapterId.trim().isEmpty) {
      throw const FormatException('Chapter entry requires chapterId string.');
    }
    final rawOrder = json['sourceOrder'] ?? json['order'];
    final rawNumber = json['chapterNumber'] ?? json['unitNumber'];
    final rawVolume = json['volumeNumber'];
    final rawScanlators = json['scanlators'] ?? json['creators'];
    final rawContext = json['context'];
    return RunnerChapterEntry(
      chapterId: chapterId.trim(),
      sourceOrder: rawOrder is num ? rawOrder.toInt() : 0,
      title: json['title'] is String ? json['title'] as String : null,
      chapterNumber: rawNumber is num ? rawNumber.toDouble() : null,
      volumeNumber: rawVolume is num ? rawVolume.toDouble() : null,
      language: json['language'] is String ? json['language'] as String : null,
      scanlators: rawScanlators is List
          ? rawScanlators.whereType<String>().toList(growable: false)
          : const <String>[],
      url: json['url'] is String ? json['url'] as String : null,
      context: rawContext is Map
          ? Map<String, Object?>.unmodifiable(stringKeyMap(rawContext))
          : const <String, Object?>{},
    );
  }

  final String chapterId;
  final int sourceOrder;
  final String? title;
  final double? chapterNumber;
  final double? volumeNumber;
  final String? language;
  final List<String> scanlators;
  final String? url;
  final Map<String, Object?> context;
}

/// Item metadata and ordered chapter list returned by `inkarr-runner`.
@immutable
final class RunnerMangaDetail {
  const RunnerMangaDetail({
    required this.detail,
    this.chapters = const <RunnerChapterEntry>[],
    this.context = const <String, Object?>{},
  });

  factory RunnerMangaDetail.fromJson(Map<String, Object?> json) {
    final rawDetail = json['detail'] is Map
        ? stringKeyMap(json['detail'] as Map)
        : json;
    final rawChapters = json['chapters'] ?? json['units'];
    final chapters = <RunnerChapterEntry>[];
    if (rawChapters is List) {
      for (final rawChapter in rawChapters) {
        if (rawChapter is Map) {
          chapters.add(RunnerChapterEntry.fromJson(stringKeyMap(rawChapter)));
        }
      }
    }
    final rawContext = json['context'] ?? json['itemContext'];
    return RunnerMangaDetail(
      detail: FulfillmentCatalogDetail.fromJson(rawDetail),
      chapters: List<RunnerChapterEntry>.unmodifiable(chapters),
      context: rawContext is Map
          ? Map<String, Object?>.unmodifiable(stringKeyMap(rawContext))
          : const <String, Object?>{},
    );
  }

  final FulfillmentCatalogDetail detail;
  final List<RunnerChapterEntry> chapters;
  final Map<String, Object?> context;
}

/// Single manga page returned by `inkarr-runner`'s `getPages` RPC endpoint.
@immutable
final class RunnerPageEntry {
  const RunnerPageEntry({
    required this.index,
    this.imageUrl,
    this.base64Data,
    this.headers = const <String, String>{},
  });

  factory RunnerPageEntry.fromJson(Map<String, Object?> json) {
    final rawIndex = json['index'];
    final rawHeaders = json['headers'];
    final rawImageUrl = json['url'] ?? json['imageUrl'];
    return RunnerPageEntry(
      index: rawIndex is num ? rawIndex.toInt() : 0,
      imageUrl: rawImageUrl is String ? rawImageUrl : null,
      base64Data: json['base64Data'] is String
          ? json['base64Data'] as String
          : null,
      headers: <String, String>{
        if (rawHeaders is Map)
          for (final entry in rawHeaders.entries)
            if (entry.key is String && entry.value is String)
              entry.key as String: entry.value as String,
      },
    );
  }

  final int index;
  final String? imageUrl;
  final String? base64Data;
  final Map<String, String> headers;
}
