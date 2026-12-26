import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Title record returned by Scryer GraphQL `titles` query.
@immutable
final class ScryerTitle {
  const ScryerTitle({
    required this.id,
    required this.name,
    required this.facet,
    required this.monitored,
    this.tvdbId,
    this.tmdbId,
    this.imdbId,
    this.anilistId,
    this.malId,
    this.year,
  });

  factory ScryerTitle.fromJson(Map<String, Object?> json) {
    return ScryerTitle(
      id: (json['id'] as String?) ?? '',
      name: (json['name'] as String?) ?? '',
      facet: (json['facet'] as String?) ?? '',
      monitored: json['monitored'] == true,
      tvdbId: json['tvdbId'] as String?,
      tmdbId: json['tmdbId'] as String?,
      imdbId: json['imdbId'] as String?,
      anilistId: json['anilistId'] as String?,
      malId: json['malId'] as String?,
      year: json['year'] as int?,
    );
  }

  final String id;
  final String name;
  final String facet;
  final bool monitored;
  final String? tvdbId;
  final String? tmdbId;
  final String? imdbId;
  final String? anilistId;
  final String? malId;
  final int? year;
}

/// Result returned by Scryer `addTitle` or `addTitleAndQueueDownload` mutations.
@immutable
final class ScryerAddTitleResult {
  const ScryerAddTitleResult({
    required this.titleId,
    required this.name,
    required this.queued,
  });

  final String titleId;
  final String name;
  final bool queued;
}

/// Client for Scryer's `/health` endpoint and Bearer-authenticated GraphQL API.
class ScryerClient {
  ScryerClient({
    required String baseUrl,
    required this._apiKey,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 30),
  }) : _client = ServiceHttpClient(
         baseUrl: baseUrl,
         serviceName: 'Scryer',
         httpClient: httpClient,
         redactor: redactor,
         timeout: timeout,
       ) {
    _client.redactor.register(_apiKey);
  }

  static const String _titlesQuery = '''
      query Titles(\$facet: MediaFacet) {
        titles(facet: \$facet) {
          id
          name
          facet
          monitored
          tvdbId
          tmdbId
          imdbId
          anilistId
          malId
          year
        }
      }
''';

  static const String _addTitleMutation = '''
      mutation AddTitle(\$input: AddTitleInput!) {
        addTitle(input: \$input) {
          title {
            id
            name
          }
        }
      }
''';

  static const String _addTitleAndQueueMutation = '''
      mutation AddTitleAndQueueDownload(\$input: AddTitleInput!) {
        addTitleAndQueueDownload(input: \$input) {
          title {
            id
            name
          }
          downloadJobId
        }
      }
''';

  final String _apiKey;
  final ServiceHttpClient _client;

  Map<String, String> get _headers => <String, String>{
    'Authorization': 'Bearer $_apiKey',
  };

  /// Checks `GET /health` on the Scryer server.
  Future<bool> getHealth() async {
    final response = await _client.send(
      http.Request('GET', _client.buildUri('/health'))
        ..headers.addAll(_headers),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _client.mapHttpError(response.statusCode, response.body);
    }
    return true;
  }

  /// Queries existing library titles for ownership sync.
  Future<List<ScryerTitle>> getTitles({String? facet}) async {
    final data = await _postGraphQl(_titlesQuery, <String, Object?>{
      if (facet != null && facet.trim().isNotEmpty)
        'facet': facet.trim().toLowerCase(),
    });
    final rawTitles = data['titles'];
    if (rawTitles is! List) {
      return const <ScryerTitle>[];
    }
    return <ScryerTitle>[
      for (final entry in rawTitles)
        if (entry is Map)
          ScryerTitle.fromJson(Map<String, Object?>.from(entry)),
    ];
  }

  /// Calls Scryer's `addTitle` GraphQL mutation.
  Future<ScryerAddTitleResult> addTitle({
    required String name,
    required String facet,
    String? tvdbId,
    String? tmdbId,
    String? imdbId,
    String? anilistId,
    String? rootFolderPath,
    bool monitored = true,
    List<String> tags = const <String>[],
  }) async {
    final data = await _postGraphQl(_addTitleMutation, <String, Object?>{
      'input': _buildAddTitleInput(
        name: name,
        facet: facet,
        tvdbId: tvdbId,
        tmdbId: tmdbId,
        imdbId: imdbId,
        anilistId: anilistId,
        rootFolderPath: rootFolderPath,
        monitored: monitored,
        tags: tags,
      ),
    });
    final payload = data['addTitle'];
    final title = payload is Map ? payload['title'] : null;
    if (title is! Map) {
      throw const UpstreamError('Scryer addTitle response is missing title.');
    }
    return ScryerAddTitleResult(
      titleId: '${title['id'] ?? ''}',
      name: (title['name'] as String?) ?? name,
      queued: false,
    );
  }

  /// Calls Scryer's `addTitleAndQueueDownload` GraphQL mutation.
  Future<ScryerAddTitleResult> addTitleAndQueueDownload({
    required String name,
    required String facet,
    String? tvdbId,
    String? tmdbId,
    String? imdbId,
    String? anilistId,
    String? rootFolderPath,
    bool monitored = true,
    List<String> tags = const <String>[],
  }) async {
    final data = await _postGraphQl(
      _addTitleAndQueueMutation,
      <String, Object?>{
        'input': _buildAddTitleInput(
          name: name,
          facet: facet,
          tvdbId: tvdbId,
          tmdbId: tmdbId,
          imdbId: imdbId,
          anilistId: anilistId,
          rootFolderPath: rootFolderPath,
          monitored: monitored,
          tags: tags,
        ),
      },
    );
    final payload = data['addTitleAndQueueDownload'];
    final title = payload is Map ? payload['title'] : null;
    if (title is! Map) {
      throw const UpstreamError(
        'Scryer addTitleAndQueueDownload response is missing title.',
      );
    }
    return ScryerAddTitleResult(
      titleId: '${title['id'] ?? ''}',
      name: (title['name'] as String?) ?? name,
      queued: true,
    );
  }

  void close() => _client.close();

  static Map<String, Object?> _buildAddTitleInput({
    required String name,
    required String facet,
    String? tvdbId,
    String? tmdbId,
    String? imdbId,
    String? anilistId,
    String? rootFolderPath,
    required bool monitored,
    required List<String> tags,
  }) => <String, Object?>{
    'name': name,
    'facet': facet.trim().toLowerCase(),
    if (tvdbId != null && tvdbId.isNotEmpty) 'tvdbId': tvdbId,
    if (tmdbId != null && tmdbId.isNotEmpty) 'tmdbId': tmdbId,
    if (imdbId != null && imdbId.isNotEmpty) 'imdbId': imdbId,
    if (anilistId != null && anilistId.isNotEmpty) 'anilistId': anilistId,
    if (rootFolderPath != null && rootFolderPath.isNotEmpty)
      'rootFolderPath': rootFolderPath,
    'monitored': monitored,
    'tags': tags,
  };

  Future<Map<String, Object?>> _postGraphQl(
    String query,
    Map<String, Object?> variables,
  ) async {
    final decoded = await _client.sendJson(
      'POST',
      '/graphql',
      headers: _headers,
      body: <String, Object?>{'query': query, 'variables': variables},
    );
    if (decoded is! Map) {
      throw const UpstreamError('Expected JSON object from Scryer.');
    }
    final errors = decoded['errors'];
    if (errors is List && errors.isNotEmpty) {
      final first = errors.first;
      final message = first is Map && first['message'] is String
          ? first['message'] as String
          : 'GraphQL error';
      throw UpstreamError(_client.redactor.redactString(message));
    }
    final data = decoded['data'];
    if (data is! Map) {
      throw const UpstreamError('Missing GraphQL data from Scryer.');
    }
    return Map<String, Object?>.from(data);
  }
}
