import 'package:meta/meta.dart';

import 'arr_v3_client.dart';

/// Movie record returned by Radarr v3 `/api/v3/movie`.
@immutable
final class RadarrMovie {
  const RadarrMovie({
    required this.id,
    required this.title,
    required this.tmdbId,
    this.imdbId,
    this.year,
    this.path,
    required this.monitored,
    required this.hasFile,
  });

  factory RadarrMovie.fromJson(Map<String, Object?> json) {
    return RadarrMovie(
      id: (json['id'] as int?) ?? 0,
      title: (json['title'] as String?) ?? '',
      tmdbId: (json['tmdbId'] as int?) ?? 0,
      imdbId: json['imdbId'] as String?,
      year: json['year'] as int?,
      path: json['path'] as String?,
      monitored: json['monitored'] == true,
      hasFile: json['hasFile'] == true,
    );
  }

  final int id;
  final String title;
  final int tmdbId;
  final String? imdbId;
  final int? year;
  final String? path;
  final bool monitored;
  final bool hasFile;
}

/// API client for Radarr v3 movie management.
class RadarrClient extends ArrV3Client {
  RadarrClient({
    required super.baseUrl,
    required super.apiKey,
    super.httpClient,
    super.redactor,
    super.timeout,
  }) : super(serviceName: 'Radarr');

  Future<List<RadarrMovie>> getMovies() async {
    final decoded = await client.sendJson(
      'GET',
      '/api/v3/movie',
      headers: headers,
    );
    return requireArrObjectList(
      decoded,
      serviceName,
    ).map(RadarrMovie.fromJson).toList(growable: false);
  }

  Future<RadarrMovie> addMovie({
    required int tmdbId,
    required String title,
    required String rootFolderPath,
    required int qualityProfileId,
    bool monitored = true,
    bool searchForMovie = true,
    String minimumAvailability = 'released',
    List<int> tags = const <int>[],
  }) async {
    final decoded = await client.sendJson(
      'POST',
      '/api/v3/movie',
      headers: headers,
      body: <String, Object?>{
        'tmdbId': tmdbId,
        'title': title,
        'rootFolderPath': rootFolderPath,
        'qualityProfileId': qualityProfileId,
        'monitored': monitored,
        'minimumAvailability': minimumAvailability,
        'tags': tags,
        'addOptions': <String, Object?>{'searchForMovie': searchForMovie},
      },
    );
    return RadarrMovie.fromJson(requireArrObject(decoded, serviceName));
  }
}
