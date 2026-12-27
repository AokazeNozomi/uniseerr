import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Paginated catalog response returned by `phonarr-runner` browse and search
/// RPC operations.
@immutable
final class RunnerCatalogPage {
  const RunnerCatalogPage({required this.items, required this.hasMore});

  final List<FulfillmentCatalogItem> items;
  final bool hasMore;

  Map<String, Object?> toJson() => <String, Object?>{
    'items': items.map((item) => item.toJson()).toList(growable: false),
    'hasMore': hasMore,
  };
}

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
       );

  /// Maximum raw media payload expected from `phonarr-runner` (`256 MiB`).
  static const int defaultMaxMediaBytes = 256 * 1024 * 1024;

  /// Default RPC response budget for [defaultMaxMediaBytes] (`~342 MiB`).
  static const int defaultMaxResponseBytes =
      ((defaultMaxMediaBytes + 2) ~/ 3) * 4 + 65536;

  final ArrRunnerRpcTransport _transport;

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
  }) async {
    _registerSecretSettings(settings);
    final json = await _transport.postJson(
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
    return _decodeCatalogPage(json);
  }

  /// Calls the runner's search operation for a staged `.px` extension.
  Future<RunnerCatalogPage> search({
    required String stagedId,
    required String query,
    int page = 1,
    int limit = 24,
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    _registerSecretSettings(settings);
    final json = await _transport.postJson(
      const <String>['rpc', 'v1', 'sessions', 'search'],
      <String, Object?>{
        'stagedId': stagedId,
        'query': query,
        'page': page,
        'limit': limit,
        'settings': settings,
      },
    );
    return _decodeCatalogPage(json);
  }

  /// Fetches full work metadata from a staged `.px` extension.
  Future<FulfillmentCatalogDetail> getWorkDetail({
    required String stagedId,
    required String externalId,
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    _registerSecretSettings(settings);
    final json = await _transport.postJson(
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
    _registerSecretSettings(settings);
    final json = await _transport.postJson(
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
  ) => _transport.fetchMedia(request);

  void close() => _transport.close();

  void _registerSecretSettings(Map<String, Object?> settings) {
    for (final secretValue in collectSecretSettingValues(settings)) {
      _transport.redactor.registerEphemeral(secretValue);
    }
  }

  RunnerCatalogPage _decodeCatalogPage(Map<String, Object?> json) {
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
    final rawHasMore = json['hasMore'];
    return RunnerCatalogPage(
      items: items,
      hasMore: rawHasMore is bool ? rawHasMore : false,
    );
  }
}
