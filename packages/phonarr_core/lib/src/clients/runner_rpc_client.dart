import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import 'internal_http_client.dart';

/// Authenticated RPC client targeting the isolated `phonarr-runner` container.
final class RunnerRpcClient {
  RunnerRpcClient({
    required String? baseUrl,
    required String? token,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 60),
    int maxResponseBytes = defaultMaxResponseBytes,
  }) : _token = token,
       _redactor = redactor ?? SecretRedactor(),
       _serviceClient = _buildServiceClient(
         baseUrl: baseUrl,
         httpClient: httpClient,
         redactor: redactor,
         timeout: timeout,
         maxResponseBytes: maxResponseBytes,
       ) {
    _redactor.register(token);
  }

  /// Maximum raw media payload expected from `phonarr-runner` (`256 MiB`).
  static const int defaultMaxMediaBytes = 256 * 1024 * 1024;

  /// Computes a safe JSON response cap accommodating base64-encoded media plus
  /// envelope overhead.
  static int responseBudgetForMediaBytes(int maxMediaBytes) =>
      ((maxMediaBytes + 2) ~/ 3) * 4 + 65536;

  /// Default RPC response budget for [defaultMaxMediaBytes] (`~342 MiB`).
  static const int defaultMaxResponseBytes =
      ((defaultMaxMediaBytes + 2) ~/ 3) * 4 + 65536;

  final String? _token;
  final SecretRedactor _redactor;
  final InternalHttpClient? _serviceClient;

  /// Returns `true` when both `RUNNER_URL` and `RUNNER_TOKEN` are configured.
  bool get isConfigured =>
      _serviceClient != null && _token != null && _token.isNotEmpty;

  /// Stages a verified `.px` bundle inside the runner.
  Future<StageArtifactResponse> stageArtifact(
    StageArtifactRequest request,
  ) async {
    final json = await _postJson(const <String>[
      'rpc',
      'v1',
      'artifacts',
      'stage',
    ], request.toJson());
    return StageArtifactResponse.fromJson(json);
  }

  /// Removes a previously staged artifact from the runner.
  Future<void> deleteArtifact(String stagedId) async {
    final client = _requireClient();
    final response = await client.send(
      http.Request(
        'DELETE',
        client.buildUriWithSegments(<String>[
          'rpc',
          'v1',
          'artifacts',
          stagedId,
        ]),
      )..headers.addAll(_headers()),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _mapError(client, response.statusCode, response.body);
    }
  }

  /// Calls the runner's browse operation for a staged `.px` extension.
  Future<List<FulfillmentCatalogItem>> browse({
    required String stagedId,
    String? query,
    String? sort,
    int page = 1,
    int limit = 24,
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    final json = await _postJson(
      const <String>['rpc', 'v1', 'sessions', 'browse'],
      <String, Object?>{
        'stagedId': stagedId,
        if (query != null && query.isNotEmpty) 'query': query,
        if (sort != null && sort.isNotEmpty) 'sort': sort,
        'page': page,
        'limit': limit,
        'settings': settings,
      },
    );
    return _decodeCatalogItems(json);
  }

  /// Calls the runner's search operation for a staged `.px` extension.
  Future<List<FulfillmentCatalogItem>> search({
    required String stagedId,
    required String query,
    int page = 1,
    int limit = 24,
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    final json = await _postJson(
      const <String>['rpc', 'v1', 'sessions', 'search'],
      <String, Object?>{
        'stagedId': stagedId,
        'query': query,
        'page': page,
        'limit': limit,
        'settings': settings,
      },
    );
    return _decodeCatalogItems(json);
  }

  /// Fetches full work metadata from a staged `.px` extension.
  Future<FulfillmentCatalogDetail> getWorkDetail({
    required String stagedId,
    required String externalId,
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    final json = await _postJson(
      const <String>['rpc', 'v1', 'sessions', 'item'],
      <String, Object?>{
        'stagedId': stagedId,
        'externalId': externalId,
        'settings': settings,
      },
    );
    return FulfillmentCatalogDetail.fromJson(json);
  }

  /// Resolves a [DownloadPlan] from a staged `.px` extension.
  Future<DownloadPlan> getDownloadPlan({
    required String stagedId,
    required String externalId,
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    final json = await _postJson(
      const <String>['rpc', 'v1', 'sessions', 'download_plan'],
      <String, Object?>{
        'stagedId': stagedId,
        'externalId': externalId,
        'settings': settings,
      },
    );
    return DownloadPlan.fromJson(json);
  }

  /// Fetches remote media bytes through the runner's SSRF-hardened proxy.
  Future<RunnerFetchMediaResponse> fetchMedia(
    RunnerFetchMediaRequest request,
  ) async {
    final json = await _postJson(const <String>[
      'rpc',
      'v1',
      'media',
      'fetch',
    ], request.toJson());
    return RunnerFetchMediaResponse.fromJson(json);
  }

  void close() => _serviceClient?.close();

  InternalHttpClient _requireClient() {
    final client = _serviceClient;
    if (client == null || _token == null || _token.isEmpty) {
      throw const ServiceUnavailableError(
        'Runner RPC client is not configured.',
      );
    }
    return client;
  }

  Map<String, String> _headers() => <String, String>{
    'x-runner-token': _token!,
    'accept': 'application/json',
  };

  Future<Map<String, Object?>> _postJson(
    List<String> segments,
    Map<String, Object?> body,
  ) async {
    final client = _requireClient();
    final request = http.Request('POST', client.buildUriWithSegments(segments))
      ..headers.addAll(_headers())
      ..headers['content-type'] = 'application/json; charset=utf-8'
      ..body = jsonEncode(body);
    final response = await client.send(request);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _mapError(client, response.statusCode, response.body);
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      throw const UpstreamError('phonarr-runner returned invalid JSON.');
    }
    if (decoded is! Map) {
      throw const UpstreamError(
        'Expected JSON object response from phonarr-runner.',
      );
    }
    return <String, Object?>{
      for (final entry in decoded.entries)
        if (entry.key is String) entry.key as String: entry.value,
    };
  }

  List<FulfillmentCatalogItem> _decodeCatalogItems(Map<String, Object?> json) {
    final rawItems = json['items'];
    if (rawItems is! List) {
      throw const UpstreamError(
        'Expected "items" array in phonarr-runner catalog response.',
      );
    }
    final items = <FulfillmentCatalogItem>[];
    for (final rawItem in rawItems) {
      if (rawItem is! Map) {
        continue;
      }
      items.add(
        FulfillmentCatalogItem.fromJson(<String, Object?>{
          for (final entry in rawItem.entries)
            if (entry.key is String) entry.key as String: entry.value,
        }),
      );
    }
    return items;
  }

  DomainError _mapError(
    InternalHttpClient client,
    int statusCode,
    String rawBody,
  ) {
    final message = client.formatHttpErrorMessage(statusCode, rawBody);
    return switch (statusCode) {
      400 => ValidationError(message),
      401 => UnauthorizedError(message),
      403 => ForbiddenError(message),
      404 => NotFoundError(message),
      429 => RateLimitError(message),
      503 => ServiceUnavailableError(message),
      _ => UpstreamError(message),
    };
  }

  static InternalHttpClient? _buildServiceClient({
    required String? baseUrl,
    required http.Client? httpClient,
    required SecretRedactor? redactor,
    required Duration timeout,
    required int maxResponseBytes,
  }) {
    if (baseUrl == null || baseUrl.trim().isEmpty) {
      return null;
    }
    return InternalHttpClient(
      baseUrl: baseUrl,
      serviceName: 'phonarr-runner',
      httpClient: httpClient,
      redactor: redactor,
      timeout: timeout,
      maxResponseBytes: maxResponseBytes,
    );
  }
}
