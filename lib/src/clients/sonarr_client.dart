import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import 'internal_http_client.dart';
import 'radarr_client.dart';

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
class SonarrClient {
  SonarrClient({
    required String baseUrl,
    required this._apiKey,
    this.serviceName = 'Sonarr',
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 30),
  }) : _client = InternalHttpClient(
         baseUrl: baseUrl,
         serviceName: serviceName,
         httpClient: httpClient,
         redactor: redactor,
         timeout: timeout,
       ) {
    _client.redactor.register(_apiKey);
  }

  final String _apiKey;
  final String serviceName;
  final InternalHttpClient _client;

  Map<String, String> get _headers => <String, String>{'X-Api-Key': _apiKey};

  Future<ArrSystemStatus> getSystemStatus() async {
    final decoded = await _client.sendJson(
      'GET',
      '/api/v3/system/status',
      headers: _headers,
    );
    return ArrSystemStatus.fromJson(_requireMap(decoded));
  }

  Future<List<SonarrSeries>> getSeries() async {
    final decoded = await _client.sendJson(
      'GET',
      '/api/v3/series',
      headers: _headers,
    );
    return _requireMapList(decoded)
        .map(SonarrSeries.fromJson)
        .toList(growable: false);
  }

  Future<List<ArrRootFolder>> getRootFolders() async {
    final decoded = await _client.sendJson(
      'GET',
      '/api/v3/rootfolder',
      headers: _headers,
    );
    return _requireMapList(decoded)
        .map(ArrRootFolder.fromJson)
        .toList(growable: false);
  }

  Future<List<ArrQualityProfile>> getQualityProfiles() async {
    final decoded = await _client.sendJson(
      'GET',
      '/api/v3/qualityprofile',
      headers: _headers,
    );
    return _requireMapList(decoded)
        .map(ArrQualityProfile.fromJson)
        .toList(growable: false);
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
    final decoded = await _client.sendJson(
      'POST',
      '/api/v3/series',
      headers: _headers,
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
    return SonarrSeries.fromJson(_requireMap(decoded));
  }

  void close() => _client.close();

  Map<String, Object?> _requireMap(Object? decoded) {
    if (decoded is Map<String, Object?>) {
      return decoded;
    }
    if (decoded is Map) {
      return Map<String, Object?>.from(decoded);
    }
    throw UpstreamError('Expected JSON object from $serviceName.');
  }

  List<Map<String, Object?>> _requireMapList(Object? decoded) {
    if (decoded is! List) {
      throw UpstreamError('Expected JSON array from $serviceName.');
    }
    return <Map<String, Object?>>[
      for (final entry in decoded)
        if (entry is Map) Map<String, Object?>.from(entry),
    ];
  }
}
