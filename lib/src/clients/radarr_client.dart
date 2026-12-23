import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import 'internal_http_client.dart';

/// Shared system status response from Radarr, Sonarr, or Whisparr v3.
@immutable
final class ArrSystemStatus {
  const ArrSystemStatus({
    required this.appName,
    required this.version,
    this.instanceName,
  });

  factory ArrSystemStatus.fromJson(Map<String, Object?> json) {
    return ArrSystemStatus(
      appName: (json['appName'] as String?) ?? 'Arr',
      version: (json['version'] as String?) ?? 'unknown',
      instanceName: json['instanceName'] as String?,
    );
  }

  final String appName;
  final String version;
  final String? instanceName;
}

/// Shared root folder descriptor from Radarr, Sonarr, or Whisparr v3.
@immutable
final class ArrRootFolder {
  const ArrRootFolder({
    required this.id,
    required this.path,
    this.freeSpaceBytes,
  });

  factory ArrRootFolder.fromJson(Map<String, Object?> json) {
    return ArrRootFolder(
      id: (json['id'] as int?) ?? 0,
      path: (json['path'] as String?) ?? '',
      freeSpaceBytes: json['freeSpace'] as int?,
    );
  }

  final int id;
  final String path;
  final int? freeSpaceBytes;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'path': path,
    if (freeSpaceBytes != null) 'freeSpaceBytes': freeSpaceBytes,
  };
}

/// Shared quality profile descriptor from Radarr, Sonarr, or Whisparr v3.
@immutable
final class ArrQualityProfile {
  const ArrQualityProfile({required this.id, required this.name});

  factory ArrQualityProfile.fromJson(Map<String, Object?> json) {
    return ArrQualityProfile(
      id: (json['id'] as int?) ?? 0,
      name: (json['name'] as String?) ?? '',
    );
  }

  final int id;
  final String name;

  Map<String, Object?> toJson() => <String, Object?>{'id': id, 'name': name};
}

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
class RadarrClient {
  RadarrClient({
    required String baseUrl,
    required this._apiKey,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 30),
  }) : _client = InternalHttpClient(
         baseUrl: baseUrl,
         serviceName: 'Radarr',
         httpClient: httpClient,
         redactor: redactor,
         timeout: timeout,
       ) {
    _client.redactor.register(_apiKey);
  }

  final String _apiKey;
  final InternalHttpClient _client;

  Map<String, String> get _headers => <String, String>{'X-Api-Key': _apiKey};

  Future<ArrSystemStatus> getSystemStatus() async {
    final decoded = await _client.sendJson(
      'GET',
      '/api/v3/system/status',
      headers: _headers,
    );
    return ArrSystemStatus.fromJson(_requireMap(decoded, 'Radarr'));
  }

  Future<List<RadarrMovie>> getMovies() async {
    final decoded = await _client.sendJson(
      'GET',
      '/api/v3/movie',
      headers: _headers,
    );
    return _requireMapList(
      decoded,
      'Radarr',
    ).map(RadarrMovie.fromJson).toList(growable: false);
  }

  Future<List<ArrRootFolder>> getRootFolders() async {
    final decoded = await _client.sendJson(
      'GET',
      '/api/v3/rootfolder',
      headers: _headers,
    );
    return _requireMapList(
      decoded,
      'Radarr',
    ).map(ArrRootFolder.fromJson).toList(growable: false);
  }

  Future<List<ArrQualityProfile>> getQualityProfiles() async {
    final decoded = await _client.sendJson(
      'GET',
      '/api/v3/qualityprofile',
      headers: _headers,
    );
    return _requireMapList(
      decoded,
      'Radarr',
    ).map(ArrQualityProfile.fromJson).toList(growable: false);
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
    final decoded = await _client.sendJson(
      'POST',
      '/api/v3/movie',
      headers: _headers,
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
    return RadarrMovie.fromJson(_requireMap(decoded, 'Radarr'));
  }

  void close() => _client.close();
}

Map<String, Object?> _requireMap(Object? decoded, String serviceName) {
  if (decoded is Map<String, Object?>) {
    return decoded;
  }
  if (decoded is Map) {
    return Map<String, Object?>.from(decoded);
  }
  throw UpstreamError('Expected JSON object from $serviceName.');
}

List<Map<String, Object?>> _requireMapList(
  Object? decoded,
  String serviceName,
) {
  if (decoded is! List) {
    throw UpstreamError('Expected JSON array from $serviceName.');
  }
  return <Map<String, Object?>>[
    for (final entry in decoded)
      if (entry is Map) Map<String, Object?>.from(entry),
  ];
}
