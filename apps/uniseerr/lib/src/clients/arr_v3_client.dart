import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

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

/// Ensures [decoded] is a JSON object map for an `*arr` v3 client.
Map<String, Object?> requireArrObject(Object? decoded, String serviceName) {
  if (decoded is Map<String, Object?>) {
    return decoded;
  }
  if (decoded is Map) {
    return Map<String, Object?>.from(decoded);
  }
  throw UpstreamError('Expected JSON object from $serviceName.');
}

/// Ensures [decoded] is a JSON array of object maps for an `*arr` v3 client.
List<Map<String, Object?>> requireArrObjectList(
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

/// Shared base client for Radarr, Sonarr, and Whisparr v3 API endpoints.
abstract class ArrV3Client {
  ArrV3Client({
    required String baseUrl,
    required this._apiKey,
    required this.serviceName,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 30),
  }) : client = ServiceHttpClient(
         baseUrl: baseUrl,
         serviceName: serviceName,
         httpClient: httpClient,
         redactor: redactor,
         timeout: timeout,
       ) {
    client.redactor.register(_apiKey);
  }

  final String _apiKey;
  final String serviceName;
  final ServiceHttpClient client;

  Map<String, String> get headers => <String, String>{'X-Api-Key': _apiKey};

  Future<ArrSystemStatus> getSystemStatus() async {
    final decoded = await client.sendJson(
      'GET',
      '/api/v3/system/status',
      headers: headers,
    );
    return ArrSystemStatus.fromJson(requireArrObject(decoded, serviceName));
  }

  Future<List<ArrRootFolder>> getRootFolders() async {
    final decoded = await client.sendJson(
      'GET',
      '/api/v3/rootfolder',
      headers: headers,
    );
    return requireArrObjectList(
      decoded,
      serviceName,
    ).map(ArrRootFolder.fromJson).toList(growable: false);
  }

  Future<List<ArrQualityProfile>> getQualityProfiles() async {
    final decoded = await client.sendJson(
      'GET',
      '/api/v3/qualityprofile',
      headers: headers,
    );
    return requireArrObjectList(
      decoded,
      serviceName,
    ).map(ArrQualityProfile.fromJson).toList(growable: false);
  }

  void close() => client.close();
}
