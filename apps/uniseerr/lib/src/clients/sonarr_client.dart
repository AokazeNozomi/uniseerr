import 'package:meta/meta.dart';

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

  Future<SonarrSeries> addSeries({
    required int tvdbId,
    required String title,
    required String rootFolderPath,
    required int qualityProfileId,
    String seriesType = 'standard',
    bool monitored = true,
    bool seasonFolder = true,
    bool searchForMissingEpisodes = true,
    List<int> tags = const <int>[],
  }) async {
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
        'addOptions': <String, Object?>{
          'searchForMissingEpisodes': searchForMissingEpisodes,
        },
      },
    );
    return SonarrSeries.fromJson(requireArrObject(decoded, serviceName));
  }
}
