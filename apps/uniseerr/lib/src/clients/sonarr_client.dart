import 'package:meta/meta.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'arr_v3_client.dart';

/// Series record returned by Sonarr v3 or Whisparr v3 `/api/v3/series`.
@immutable
final class SonarrSeries {
  const SonarrSeries({
    required this.id,
    required this.title,
    required this.tvdbId,
    this.tmdbId,
    this.imdbId,
    this.year,
    this.path,
    this.seriesType,
    required this.monitored,
    required this.episodeFileCount,
    required this.episodeCount,
  });

  factory SonarrSeries.fromJson(Map<String, Object?> json) {
    final statistics = json['statistics'] is Map
        ? Map<String, Object?>.from(json['statistics'] as Map)
        : const <String, Object?>{};
    return SonarrSeries(
      id: (json['id'] as int?) ?? 0,
      title: (json['title'] as String?) ?? '',
      tvdbId: (json['tvdbId'] as int?) ?? 0,
      tmdbId: json['tmdbId'] as int?,
      imdbId: json['imdbId'] as String?,
      year: json['year'] as int?,
      path: json['path'] as String?,
      seriesType: json['seriesType'] as String?,
      monitored: json['monitored'] == true,
      episodeFileCount: (statistics['episodeFileCount'] as int?) ?? 0,
      episodeCount: (statistics['episodeCount'] as int?) ?? 0,
    );
  }

  final int id;
  final String title;
  final int tvdbId;
  final int? tmdbId;
  final String? imdbId;
  final int? year;
  final String? path;
  final String? seriesType;
  final bool monitored;
  final int episodeFileCount;
  final int episodeCount;

  bool get hasFiles => episodeFileCount > 0;
}

/// API client for Sonarr v3 and Whisparr v3 series management.
class SonarrClient extends ArrV3Client {
  SonarrClient({
    required super.baseUrl,
    required super.apiKey,
    super.serviceName = 'Sonarr',
    super.httpClient,
    super.redactor,
    super.timeout,
  });

  Future<List<SonarrSeries>> getSeries() async {
    final decoded = await client.sendJson(
      'GET',
      '/api/v3/series',
      headers: headers,
    );
    return requireArrObjectList(
      decoded,
      serviceName,
    ).map(SonarrSeries.fromJson).toList(growable: false);
  }

  /// Looks up an existing series by [tvdbId], returning the raw JSON payload
  /// so callers can issue `PUT /api/v3/series/{id}` without dropping fields.
  Future<Map<String, Object?>?> findSeriesByTvdbId(int tvdbId) async {
    final decoded = await client.sendJson(
      'GET',
      '/api/v3/series',
      headers: headers,
      queryParameters: <String, Object?>{'tvdbId': tvdbId},
    );
    final list = requireArrObjectList(decoded, serviceName);
    for (final entry in list) {
      if (entry['tvdbId'] == tvdbId) {
        return entry;
      }
    }
    return null;
  }

  /// Updates an existing series via `PUT /api/v3/series/{id}`.
  Future<SonarrSeries> updateSeries(Map<String, Object?> seriesPayload) async {
    final id = seriesPayload['id'];
    if (id is! int || id <= 0) {
      throw ValidationError(
        '$serviceName updateSeries requires a positive integer id.',
      );
    }
    final decoded = await client.sendJson(
      'PUT',
      '/api/v3/series/$id',
      headers: headers,
      body: seriesPayload,
    );
    return SonarrSeries.fromJson(requireArrObject(decoded, serviceName));
  }

  /// Triggers a `SeasonSearch` command for [seasonNumber] of [seriesId].
  Future<Map<String, Object?>> triggerSeasonSearch({
    required int seriesId,
    required int seasonNumber,
  }) async {
    final decoded = await client.sendJson(
      'POST',
      '/api/v3/command',
      headers: headers,
      body: <String, Object?>{
        'name': 'SeasonSearch',
        'seriesId': seriesId,
        'seasonNumber': seasonNumber,
      },
    );
    return requireArrObject(decoded, serviceName);
  }

  Future<SonarrSeries> addSeries({
    required int tvdbId,
    required String title,
    required String rootFolderPath,
    required int qualityProfileId,
    String seriesType = 'standard',
    bool monitored = true,
    bool seasonFolder = true,
    bool searchForMissingEpisodes = true,
    List<int>? monitoredSeasons,
    String? monitorMode,
    List<int> tags = const <int>[],
  }) async {
    final resolvedMonitor =
        monitorMode ?? (monitoredSeasons != null ? 'none' : null);
    final decoded = await client.sendJson(
      'POST',
      '/api/v3/series',
      headers: headers,
      body: <String, Object?>{
        'tvdbId': tvdbId,
        'title': title,
        'rootFolderPath': rootFolderPath,
        'qualityProfileId': qualityProfileId,
        'seriesType': seriesType,
        'monitored': monitored,
        'seasonFolder': seasonFolder,
        'tags': tags,
        if (monitoredSeasons != null)
          'seasons': <Map<String, Object?>>[
            for (final seasonNumber in monitoredSeasons)
              <String, Object?>{
                'seasonNumber': seasonNumber,
                'monitored': true,
              },
          ],
        'addOptions': <String, Object?>{
          'monitor': ?resolvedMonitor,
          'searchForMissingEpisodes': searchForMissingEpisodes,
        },
      },
    );
    return SonarrSeries.fromJson(requireArrObject(decoded, serviceName));
  }

  /// Adds [tagLabel] to an existing series matched by [seriesId] or [tvdbId],
  /// preserving all other series fields. Skips the `PUT` when the tag is
  /// already present.
  Future<void> addTagToSeries({
    int? seriesId,
    int? tvdbId,
    required String tagLabel,
  }) async {
    if (seriesId == null && tvdbId == null) {
      throw ValidationError(
        '$serviceName addTagToSeries requires seriesId or tvdbId.',
      );
    }
    Map<String, Object?>? match;
    if (seriesId != null) {
      final decoded = await client.sendJson(
        'GET',
        '/api/v3/series',
        headers: headers,
      );
      final seriesList = requireArrObjectList(decoded, serviceName);
      for (final entry in seriesList) {
        if (entry['id'] == seriesId) {
          match = entry;
          break;
        }
      }
      if (match == null && tvdbId != null) {
        for (final entry in seriesList) {
          if (entry['tvdbId'] == tvdbId) {
            match = entry;
            break;
          }
        }
      }
    } else {
      match = await findSeriesByTvdbId(tvdbId!);
    }
    if (match == null) {
      throw NotFoundError('$serviceName series was not found for tag update.');
    }
    final id = match['id'];
    if (id is! int || id <= 0) {
      throw UpstreamError(
        '$serviceName series payload is missing a valid integer id.',
      );
    }
    final tagId = await ensureTag(tagLabel);
    final rawTags = match['tags'];
    final tags = <int>[
      if (rawTags is List)
        for (final entry in rawTags)
          if (entry is int) entry,
    ];
    if (tags.contains(tagId)) {
      return;
    }
    tags.add(tagId);
    final updatedPayload = <String, Object?>{...match, 'tags': tags};
    await updateSeries(updatedPayload);
  }
}
