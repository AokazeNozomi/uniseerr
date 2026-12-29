import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/inkarr_models.dart';
import '../domain/runner_rpc_models.dart';

export '../domain/runner_rpc_models.dart';

/// Authenticated RPC client targeting the isolated `inkarr-runner` container.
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
         serviceName: 'inkarr-runner',
         httpClient: httpClient,
         redactor: redactor,
         timeout: timeout,
         maxResponseBytes: maxResponseBytes,
       ) {
    _catalogClient = ArrRunnerCatalogClient(_transport);
  }

  /// Maximum raw page or media payload expected from `inkarr-runner` (`64 MiB`).
  static const int defaultMaxMediaBytes = 64 * 1024 * 1024;

  /// Default RPC response budget matching [defaultMaxMediaBytes] (`~85.4 MiB`).
  static const int defaultMaxResponseBytes =
      ((defaultMaxMediaBytes + 2) ~/ 3) * 4 + 65536;

  final ArrRunnerRpcTransport _transport;
  late final ArrRunnerCatalogClient _catalogClient;

  /// Returns `true` when both `RUNNER_URL` and `RUNNER_TOKEN` are configured.
  bool get isConfigured => _transport.isConfigured;

  /// Stages a verified extension artifact inside `inkarr-runner`.
  Future<StageArtifactResponse> stageArtifact(StageArtifactRequest request) =>
      _transport.stageArtifact(request);

  /// Removes a previously staged artifact from `inkarr-runner`.
  Future<void> deleteArtifact(String stagedId) =>
      _transport.deleteArtifact(stagedId);

  /// Fetches and parses a multi-ecosystem extension repository index inside the
  /// isolated runner.
  Future<List<RunnerCatalogEntry>> fetchCatalog({
    required ExtensionEcosystem ecosystem,
    required String indexUrl,
  }) async {
    final json = await _transport.postJson(
      const <String>['rpc', 'v1', 'catalogs', 'fetch'],
      <String, Object?>{
        'ecosystem': ecosystem.wireValue,
        'repositoryUrl': indexUrl,
      },
    );
    final rawEntries = json['entries'] ?? json['extensions'] ?? json['items'];
    if (rawEntries is! List) {
      throw const UpstreamError(
        'Expected "entries" array in inkarr-runner catalog response.',
      );
    }
    final entries = <RunnerCatalogEntry>[];
    for (final rawEntry in rawEntries) {
      if (rawEntry is! Map) {
        continue;
      }
      try {
        entries.add(
          RunnerCatalogEntry.fromJson(
            stringKeyMap(rawEntry),
            defaultEcosystem: ecosystem,
          ),
        );
      } on FormatException catch (error) {
        throw ValidationError(
          'Malformed catalog entry from inkarr-runner: ${error.message}',
        );
      }
    }
    return entries;
  }

  /// Calls the runner's browse operation for a staged extension.
  ///
  /// Omits `limit` from the RPC payload when `null` so upstream page hits are
  /// returned untruncated.
  Future<RunnerCatalogPage> browse({
    required String stagedId,
    String? mode,
    String? query,
    String? cursor,
    int page = 1,
    int? limit,
    Map<String, Object?> settings = const <String, Object?>{},
  }) => _catalogClient.browse(
    stagedId: stagedId,
    mode: mode,
    query: query,
    cursor: cursor,
    page: page,
    limit: limit,
    settings: settings,
  );

  /// Calls the runner's search operation for a staged extension.
  ///
  /// Omits `limit` from the RPC payload when `null` so upstream page hits are
  /// returned untruncated.
  Future<RunnerCatalogPage> search({
    required String stagedId,
    required String query,
    String? cursor,
    int page = 1,
    int? limit,
    Map<String, Object?> settings = const <String, Object?>{},
  }) => _catalogClient.search(
    stagedId: stagedId,
    query: query,
    cursor: cursor,
    page: page,
    limit: limit,
    settings: settings,
  );

  /// Fetches full manga metadata and chapter list from a staged extension.
  Future<RunnerMangaDetail> getItem({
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
      return RunnerMangaDetail.fromJson(json);
    } on FormatException catch (error) {
      throw UpstreamError(
        'Malformed item response from inkarr-runner: ${error.message}',
      );
    }
  }

  /// Fetches ordered page entries (URL or inline base64 image data) for one
  /// chapter from a staged extension.
  Future<List<RunnerPageEntry>> getPages({
    required String stagedId,
    required String externalId,
    required String chapterId,
    String? chapterTitle,
    String? chapterUrl,
    Map<String, Object?> itemContext = const <String, Object?>{},
    Map<String, Object?> chapterContext = const <String, Object?>{},
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    _catalogClient.registerSecretSettings(settings);
    final json = await _transport.postJson(
      const <String>['rpc', 'v1', 'sessions', 'pages'],
      <String, Object?>{
        'stagedId': stagedId,
        'externalId': externalId,
        'chapterId': chapterId,
        'chapterTitle': ?chapterTitle,
        'chapterUrl': ?chapterUrl,
        if (itemContext.isNotEmpty) 'itemContext': itemContext,
        if (chapterContext.isNotEmpty) 'chapterContext': chapterContext,
        'settings': settings,
      },
    );
    final rawPages = json['pages'];
    if (rawPages is! List) {
      throw const UpstreamError(
        'Expected "pages" array in inkarr-runner pages response.',
      );
    }
    final pages = <RunnerPageEntry>[];
    for (final rawPage in rawPages) {
      if (rawPage is! Map) {
        continue;
      }
      pages.add(RunnerPageEntry.fromJson(stringKeyMap(rawPage)));
    }
    return pages;
  }

  /// Fetches remote image/media bytes through the runner's egress-sandboxed
  /// proxy.
  Future<RunnerFetchMediaResponse> fetchMedia(
    RunnerFetchMediaRequest request,
  ) => _transport.fetchMedia(request);

  /// Streams remote image/media bytes from `inkarr-runner` directly into
  /// [destinationFile] without base64 decoding or buffering the full payload in
  /// memory.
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
