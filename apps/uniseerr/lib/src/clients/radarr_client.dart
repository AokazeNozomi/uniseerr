import 'package:meta/meta.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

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

  /// Adds [tagLabel] to an existing movie matched by [movieId] or [tmdbId],
  /// preserving all other movie fields. Skips the `PUT` when the tag is
  /// already present.
  Future<void> addTagToMovie({
    int? movieId,
    int? tmdbId,
    required String tagLabel,
  }) async {
    if (movieId == null && tmdbId == null) {
      throw const ValidationError(
        'Radarr addTagToMovie requires movieId or tmdbId.',
      );
    }
    final decoded = await client.sendJson(
      'GET',
      '/api/v3/movie',
      headers: headers,
    );
    final movies = requireArrObjectList(decoded, serviceName);
    Map<String, Object?>? match;
    if (movieId != null) {
      for (final entry in movies) {
        if (entry['id'] == movieId) {
          match = entry;
          break;
        }
      }
    }
    if (match == null && tmdbId != null) {
      for (final entry in movies) {
        if (entry['tmdbId'] == tmdbId) {
          match = entry;
          break;
        }
      }
    }
    if (match == null) {
      throw const NotFoundError('Radarr movie was not found for tag update.');
    }
    final id = match['id'];
    if (id is! int || id <= 0) {
      throw const UpstreamError(
        'Radarr movie payload is missing a valid integer id.',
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
    await client.sendJson(
      'PUT',
      '/api/v3/movie/$id',
      headers: headers,
      body: updatedPayload,
    );
  }
}
