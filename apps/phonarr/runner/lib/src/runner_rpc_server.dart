import 'dart:io';

import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf_router/shelf_router.dart';
import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'artifact_stage_store.dart';
import 'px_extension_runtime.dart';

/// Authenticated HTTP server exposing Runner RPC v1 over `shelf`, backed by
/// the shared [ArrRunnerRpcServer] scaffolding.
final class RunnerRpcServer {
  RunnerRpcServer({
    required String runnerToken,
    required this.stageStore,
    required this.extensionRuntime,
    required this.mediaFetcher,
    SecretRedactor? redactor,
    Logger? logger,
  }) {
    _server = ArrRunnerRpcServer(
      runnerToken: runnerToken,
      mediaFetcher: mediaFetcher,
      onStageArtifact: stageStore.stage,
      onDeleteArtifact: _deleteArtifactAndCookies,
      registerRoutes: _registerSessionRoutes,
      maxStageRequestBodyBytes: maxStageRequestBodyBytes,
      maxDefaultRequestBodyBytes: maxDefaultRequestBodyBytes,
      redactor: redactor,
      logger: logger,
    );
  }

  static const String tokenHeaderName = ArrRunnerRpcServer.tokenHeaderName;
  static const int maxStageRequestBodyBytes = 16 * 1024 * 1024;
  static const int maxDefaultRequestBodyBytes = 1024 * 1024;
  static const int defaultMaxMediaFetchBytes = 256 * 1024 * 1024;

  final ArtifactStageStore stageStore;
  final PxExtensionRuntime extensionRuntime;
  final RunnerMediaFetcher mediaFetcher;
  late final ArrRunnerRpcServer _server;

  /// Shelf handler for in-process testing or custom server mounting.
  shelf.Handler get handler => _server.handler;

  /// Whether the underlying HTTP server is currently bound and listening.
  bool get isRunning => _server.isRunning;

  /// Binds and starts the HTTP server on [bindHost]:[port].
  Future<HttpServer> start({required String bindHost, required int port}) =>
      _server.start(bindHost: bindHost, port: port);

  /// Stops accepting requests and closes the underlying HTTP server.
  Future<void> close({bool force = false}) => _server.close(force: force);

  void _registerSessionRoutes(Router router) {
    router
      ..post('/rpc/v1/sessions/browse', _handleBrowse)
      ..post('/rpc/v1/sessions/search', _handleSearch)
      ..post('/rpc/v1/sessions/item', _handleItem)
      ..post('/rpc/v1/sessions/download_plan', _handleDownloadPlan);
  }

  Future<void> _deleteArtifactAndCookies(String stagedId) async {
    final safeId = validateSafeIdentifier(stagedId, fieldName: 'stagedId');
    try {
      await stageStore.delete(safeId);
    } finally {
      extensionRuntime.clearCookies(safeId);
    }
  }

  Future<shelf.Response> _handleBrowse(shelf.Request request) async {
    final json = await ArrRunnerRpcServer.readJsonBody(
      request,
      maxBytes: maxDefaultRequestBodyBytes,
    );
    final stagedId = validateSafeIdentifier(
      ArrRunnerRpcServer.requireString(json, 'stagedId'),
      fieldName: 'stagedId',
    );
    final sort = ArrRunnerRpcServer.optionalString(json, 'sort') ?? '';
    final page = ArrRunnerRpcServer.optionalInt(json, 'page') ?? 1;
    final query = ArrRunnerRpcServer.optionalString(json, 'query');
    final limit = ArrRunnerRpcServer.optionalInt(json, 'limit');
    if (limit != null && limit < 1) {
      throw const ValidationError('Field "limit" must be >= 1.');
    }
    final rawFilters = ArrRunnerRpcServer.optionalObjectMap(json, 'filters');
    final filters = (query != null && query.isNotEmpty) || limit != null
        ? <String, Object?>{
            ...rawFilters,
            if (query != null &&
                query.isNotEmpty &&
                !rawFilters.containsKey('query'))
              'query': query,
            if (limit != null && !rawFilters.containsKey('limit'))
              'limit': limit,
          }
        : rawFilters;
    final settings = ArrRunnerRpcServer.optionalObjectMap(json, 'settings');

    final package = await stageStore.loadPackage(stagedId);
    final catalogPage = await extensionRuntime.browse(
      extensionKey: stagedId,
      package: package,
      sort: sort,
      page: page,
      filters: filters,
      settings: settings,
    );
    return ArrRunnerRpcServer.jsonResponse(catalogPage.toJson());
  }

  Future<shelf.Response> _handleSearch(shelf.Request request) async {
    final json = await ArrRunnerRpcServer.readJsonBody(
      request,
      maxBytes: maxDefaultRequestBodyBytes,
    );
    final stagedId = validateSafeIdentifier(
      ArrRunnerRpcServer.requireString(json, 'stagedId'),
      fieldName: 'stagedId',
    );
    final query = ArrRunnerRpcServer.requireString(json, 'query');
    final page = ArrRunnerRpcServer.optionalInt(json, 'page') ?? 1;
    final limit = ArrRunnerRpcServer.optionalInt(json, 'limit');
    if (limit != null && limit < 1) {
      throw const ValidationError('Field "limit" must be >= 1.');
    }
    final rawFilters = ArrRunnerRpcServer.optionalObjectMap(json, 'filters');
    final filters = limit != null && !rawFilters.containsKey('limit')
        ? <String, Object?>{...rawFilters, 'limit': limit}
        : rawFilters;
    final settings = ArrRunnerRpcServer.optionalObjectMap(json, 'settings');

    final package = await stageStore.loadPackage(stagedId);
    final catalogPage = await extensionRuntime.search(
      extensionKey: stagedId,
      package: package,
      query: query,
      page: page,
      filters: filters,
      settings: settings,
    );
    return ArrRunnerRpcServer.jsonResponse(catalogPage.toJson());
  }

  Future<shelf.Response> _handleItem(shelf.Request request) async {
    final json = await ArrRunnerRpcServer.readJsonBody(
      request,
      maxBytes: maxDefaultRequestBodyBytes,
    );
    final stagedId = validateSafeIdentifier(
      ArrRunnerRpcServer.requireString(json, 'stagedId'),
      fieldName: 'stagedId',
    );
    final externalId = ArrRunnerRpcServer.requireString(json, 'externalId');
    final settings = ArrRunnerRpcServer.optionalObjectMap(json, 'settings');

    final package = await stageStore.loadPackage(stagedId);
    final detail = await extensionRuntime.getWorkDetail(
      extensionKey: stagedId,
      package: package,
      externalId: externalId,
      settings: settings,
    );
    return ArrRunnerRpcServer.jsonResponse(detail.toJson());
  }

  Future<shelf.Response> _handleDownloadPlan(shelf.Request request) async {
    final json = await ArrRunnerRpcServer.readJsonBody(
      request,
      maxBytes: maxDefaultRequestBodyBytes,
    );
    final stagedId = validateSafeIdentifier(
      ArrRunnerRpcServer.requireString(json, 'stagedId'),
      fieldName: 'stagedId',
    );
    final externalId = ArrRunnerRpcServer.requireString(json, 'externalId');
    final settings = ArrRunnerRpcServer.optionalObjectMap(json, 'settings');

    final package = await stageStore.loadPackage(stagedId);
    final plan = await extensionRuntime.getDownloadPlan(
      extensionKey: stagedId,
      package: package,
      externalId: externalId,
      settings: settings,
    );
    return ArrRunnerRpcServer.jsonResponse(plan.toJson());
  }
}
