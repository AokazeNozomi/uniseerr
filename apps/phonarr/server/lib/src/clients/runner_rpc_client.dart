import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

export 'package:uniseerr_core/arr_server.dart' show RunnerCatalogPage;

/// Authenticated RPC client targeting the isolated `phonarr-runner` container.
final class RunnerRpcClient {
  RunnerRpcClient({
    required String? baseUrl,
    required String? token,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 60),
    int maxResponseBytes = defaultMaxResponseBytes,
  }) : _transport = ArrRunnerRpcTransport(
         baseUrl: baseUrl,
         token: token,
         serviceName: 'phonarr-runner',
         httpClient: httpClient,
         redactor: redactor,
         timeout: timeout,
         maxResponseBytes: maxResponseBytes,
       ) {
    _catalogClient = ArrRunnerCatalogClient(_transport);
  }

  /// Maximum raw media payload expected from `phonarr-runner` (`256 MiB`).
  static const int defaultMaxMediaBytes = 256 * 1024 * 1024;

  /// Default RPC response budget for [defaultMaxMediaBytes] (`~342 MiB`).
  static const int defaultMaxResponseBytes =
      ((defaultMaxMediaBytes + 2) ~/ 3) * 4 + 65536;

  final ArrRunnerRpcTransport _transport;
  late final ArrRunnerCatalogClient _catalogClient;

  /// Shared secret redactor used across RPC transport and error mapping.
  SecretRedactor get redactor => _transport.redactor;

  /// Returns `true` when both `RUNNER_URL` and `RUNNER_TOKEN` are configured.
  bool get isConfigured => _transport.isConfigured;

  /// Stages a verified `.px` bundle inside the runner.
  Future<StageArtifactResponse> stageArtifact(StageArtifactRequest request) =>
      _transport.stageArtifact(request);

  /// Removes a previously staged artifact from the runner.
  Future<void> deleteArtifact(String stagedId) =>
      _transport.deleteArtifact(stagedId);

  /// Calls the runner's browse operation for a staged `.px` extension.
  Future<RunnerCatalogPage> browse({
    required String stagedId,
    String? query,
    String? sort,
    int page = 1,
    int limit = 24,
    Map<String, Object?> settings = const <String, Object?>{},
  }) => _catalogClient.browse(
    stagedId: stagedId,
    query: query,
    sort: sort,
    page: page,
    limit: limit,
    settings: settings,
  );

  /// Calls the runner's search operation for a staged `.px` extension.
  Future<RunnerCatalogPage> search({
    required String stagedId,
    required String query,
    int page = 1,
    int limit = 24,
    Map<String, Object?> settings = const <String, Object?>{},
  }) => _catalogClient.search(
    stagedId: stagedId,
    query: query,
    page: page,
    limit: limit,
    settings: settings,
  );

  /// Fetches full work metadata from a staged `.px` extension.
  Future<FulfillmentCatalogDetail> getWorkDetail({
    required String stagedId,
    required String externalId,
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    _catalogClient.registerSecretSettings(settings);
    final json = await _transport.postJson(
      const <String>['rpc', 'v1', 'sessions', 'item'],
      <String, Object?>{
        'stagedId': stagedId,
        'externalId': externalId,
        'settings': settings,
      },
    );
    try {
      return FulfillmentCatalogDetail.fromJson(json);
    } on FormatException catch (error) {
      throw UpstreamError(
        'Malformed item response from phonarr-runner: ${error.message}',
      );
    }
  }

  /// Resolves a [DownloadPlan] from a staged `.px` extension.
  Future<DownloadPlan> getDownloadPlan({
    required String stagedId,
    required String externalId,
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    _catalogClient.registerSecretSettings(settings);
    final json = await _transport.postJson(
      const <String>['rpc', 'v1', 'sessions', 'download_plan'],
      <String, Object?>{
        'stagedId': stagedId,
        'externalId': externalId,
        'settings': settings,
      },
    );
    try {
      return DownloadPlan.fromJson(json);
    } on FormatException catch (error) {
      throw UpstreamError(
        'Malformed download plan from phonarr-runner: ${error.message}',
      );
    }
  }

  /// Fetches remote media bytes through the runner's SSRF-hardened proxy.
  Future<RunnerFetchMediaResponse> fetchMedia(
    RunnerFetchMediaRequest request,
  ) => _transport.fetchMedia(request);

  /// Streams remote media bytes from the runner directly into [destinationFile]
  /// without base64 decoding or buffering the full payload in memory.
  Future<StreamedMediaFileResult> streamMediaToFile(
    RunnerFetchMediaRequest request,
    File destinationFile, {
    int? maxBytes,
    Duration? timeout,
  }) => _transport.streamMediaToFile(
    request,
    destinationFile,
    maxBytes: maxBytes,
    timeout: timeout,
  );

  void close() => _transport.close();
}
