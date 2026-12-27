import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';
import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'artifact_stage_store.dart';
import 'px_extension_runtime.dart';

/// Authenticated HTTP server exposing Runner RPC v1 over `shelf`.
final class RunnerRpcServer {
  RunnerRpcServer({
    required String runnerToken,
    required this.stageStore,
    required this.extensionRuntime,
    required this.mediaFetcher,
    SecretRedactor? redactor,
    this._logger,
  }) : _runnerToken = runnerToken,
       _redactor = redactor ?? SecretRedactor() {
    if (runnerToken.isEmpty) {
      throw ArgumentError.value(
        runnerToken,
        'runnerToken',
        'Must not be empty.',
      );
    }
    _redactor.register(runnerToken);
    _handler = _buildHandler();
  }

  static const String tokenHeaderName = 'x-runner-token';
  static const int maxStageRequestBodyBytes = 16 * 1024 * 1024;
  static const int maxDefaultRequestBodyBytes = 1024 * 1024;
  static const int defaultMaxMediaFetchBytes = 256 * 1024 * 1024;

  final String _runnerToken;
  final ArtifactStageStore stageStore;
  final PxExtensionRuntime extensionRuntime;
  final RunnerMediaFetcher mediaFetcher;
  final SecretRedactor _redactor;
  final Logger? _logger;

  late final shelf.Handler _handler;
  HttpServer? _server;

  /// Shelf handler for in-process testing or custom server mounting.
  shelf.Handler get handler => _handler;

  /// Binds and starts the HTTP server on [bindHost]:[port].
  Future<HttpServer> start({
    required String bindHost,
    required int port,
  }) async {
    if (_server != null) {
      throw StateError('RunnerRpcServer is already running.');
    }
    final server = await shelf_io.serve(_handler, bindHost, port);
    server.autoCompress = true;
    _server = server;
    return server;
  }

  /// Stops accepting requests and closes the underlying HTTP server.
  Future<void> close({bool force = false}) async {
    final server = _server;
    _server = null;
    if (server != null) {
      await server.close(force: force);
    }
  }

  shelf.Handler _buildHandler() {
    final router = Router()
      ..get('/healthz', _handleHealth)
      ..post('/rpc/v1/artifacts/stage', _handleStageArtifact)
      ..delete('/rpc/v1/artifacts/<stagedId>', _handleDeleteArtifact)
      ..post('/rpc/v1/sessions/browse', _handleBrowse)
      ..post('/rpc/v1/sessions/search', _handleSearch)
      ..post('/rpc/v1/sessions/item', _handleItem)
      ..post('/rpc/v1/sessions/download_plan', _handleDownloadPlan)
      ..post('/rpc/v1/media/fetch', _handleFetchMedia);

    return const shelf.Pipeline()
        .addMiddleware(
          securityHeadersMiddleware(
            isNoStorePath: (Uri uri) => uri.path.startsWith('/rpc/'),
          ),
        )
        .addMiddleware(
          domainErrorMiddleware(redactor: _redactor, logger: _logger),
        )
        .addMiddleware(_requireRunnerTokenMiddleware())
        .addHandler(router.call);
  }

  shelf.Middleware _requireRunnerTokenMiddleware() {
    return (shelf.Handler innerHandler) {
      return (shelf.Request request) async {
        final isHealthCheck =
            request.method.toUpperCase() == 'GET' &&
            request.url.path == 'healthz' &&
            request.requestedUri.path == '/healthz';
        if (isHealthCheck) {
          return innerHandler(request);
        }

        final providedToken = request.headers[tokenHeaderName];
        if (providedToken == null ||
            providedToken.isEmpty ||
            !constantTimeEqualsString(providedToken, _runnerToken)) {
          throw const UnauthorizedError('Missing or invalid X-Runner-Token.');
        }

        return innerHandler(request);
      };
    };
  }

  Future<shelf.Response> _handleHealth(shelf.Request request) async {
    return _jsonResponse(const <String, Object?>{'status': 'ok'});
  }

  Future<shelf.Response> _handleStageArtifact(shelf.Request request) async {
    final json = await _readJsonBody(
      request,
      maxBytes: maxStageRequestBodyBytes,
    );
    final StageArtifactRequest stageRequest;
    try {
      stageRequest = StageArtifactRequest.fromJson(json);
    } on FormatException catch (error) {
      throw ValidationError(error.message);
    }
    final response = await stageStore.stage(stageRequest);
    return _jsonResponse(response.toJson());
  }

  Future<shelf.Response> _handleDeleteArtifact(
    shelf.Request request,
    String stagedId,
  ) async {
    try {
      await stageStore.delete(stagedId);
    } finally {
      extensionRuntime.clearCookies(stagedId);
    }
    return _jsonResponse(<String, Object?>{
      'deleted': true,
      'stagedId': stagedId,
    });
  }

  Future<shelf.Response> _handleBrowse(shelf.Request request) async {
    final json = await _readJsonBody(request);
    final stagedId = _requireString(json, 'stagedId');
    final sort = _optionalString(json, 'sort') ?? '';
    final page = _optionalInt(json, 'page') ?? 1;
    final query = _optionalString(json, 'query');
    final limit = _optionalInt(json, 'limit');
    if (limit != null && limit < 1) {
      throw const ValidationError('Field "limit" must be >= 1.');
    }
    final rawFilters = _optionalObjectMap(json, 'filters');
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
    final settings = _optionalObjectMap(json, 'settings');

    final package = await stageStore.loadPackage(stagedId);
    final catalogPage = await extensionRuntime.browse(
      extensionKey: stagedId,
      package: package,
      sort: sort,
      page: page,
      filters: filters,
      settings: settings,
    );
    return _jsonResponse(catalogPage.toJson());
  }

  Future<shelf.Response> _handleSearch(shelf.Request request) async {
    final json = await _readJsonBody(request);
    final stagedId = _requireString(json, 'stagedId');
    final query = _requireString(json, 'query');
    final page = _optionalInt(json, 'page') ?? 1;
    final limit = _optionalInt(json, 'limit');
    if (limit != null && limit < 1) {
      throw const ValidationError('Field "limit" must be >= 1.');
    }
    final rawFilters = _optionalObjectMap(json, 'filters');
    final filters = limit != null && !rawFilters.containsKey('limit')
        ? <String, Object?>{...rawFilters, 'limit': limit}
        : rawFilters;
    final settings = _optionalObjectMap(json, 'settings');

    final package = await stageStore.loadPackage(stagedId);
    final catalogPage = await extensionRuntime.search(
      extensionKey: stagedId,
      package: package,
      query: query,
      page: page,
      filters: filters,
      settings: settings,
    );
    return _jsonResponse(catalogPage.toJson());
  }

  Future<shelf.Response> _handleItem(shelf.Request request) async {
    final json = await _readJsonBody(request);
    final stagedId = _requireString(json, 'stagedId');
    final externalId = _requireString(json, 'externalId');
    final settings = _optionalObjectMap(json, 'settings');

    final package = await stageStore.loadPackage(stagedId);
    final detail = await extensionRuntime.getWorkDetail(
      extensionKey: stagedId,
      package: package,
      externalId: externalId,
      settings: settings,
    );
    return _jsonResponse(detail.toJson());
  }

  Future<shelf.Response> _handleDownloadPlan(shelf.Request request) async {
    final json = await _readJsonBody(request);
    final stagedId = _requireString(json, 'stagedId');
    final externalId = _requireString(json, 'externalId');
    final settings = _optionalObjectMap(json, 'settings');

    final package = await stageStore.loadPackage(stagedId);
    final plan = await extensionRuntime.getDownloadPlan(
      extensionKey: stagedId,
      package: package,
      externalId: externalId,
      settings: settings,
    );
    return _jsonResponse(plan.toJson());
  }

  Future<shelf.Response> _handleFetchMedia(shelf.Request request) async {
    final json = await _readJsonBody(request);
    final RunnerFetchMediaRequest fetchRequest;
    try {
      fetchRequest = RunnerFetchMediaRequest.fromJson(json);
    } on FormatException catch (error) {
      throw ValidationError(error.message);
    }
    final response = await mediaFetcher.fetch(fetchRequest);
    return _jsonResponse(response.toJson());
  }

  Future<Map<String, Object?>> _readJsonBody(
    shelf.Request request, {
    int maxBytes = maxDefaultRequestBodyBytes,
  }) async {
    final contentType = request.headers['content-type'];
    final mediaType = contentType?.split(';').first.trim().toLowerCase();
    if (mediaType != 'application/json') {
      throw const UnsupportedMediaTypeError(
        'Expected Content-Type: application/json.',
      );
    }

    final declaredLength = request.contentLength;
    if (declaredLength != null && declaredLength > maxBytes) {
      throw ValidationError(
        'Request body exceeds maximum allowed size of $maxBytes bytes.',
      );
    }

    final builder = BytesBuilder(copy: false);
    var totalBytes = 0;
    await for (final chunk in request.read()) {
      totalBytes += chunk.length;
      if (totalBytes > maxBytes) {
        throw ValidationError(
          'Request body exceeds maximum allowed size of $maxBytes bytes.',
        );
      }
      builder.add(chunk);
    }

    final String rawText;
    try {
      rawText = utf8.decode(builder.takeBytes(), allowMalformed: false);
    } on FormatException {
      throw const ValidationError('Request body must be valid UTF-8.');
    }
    if (rawText.trim().isEmpty) {
      throw const ValidationError('Request body must be a JSON object.');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(rawText);
    } on FormatException {
      throw const ValidationError('Request body contains invalid JSON.');
    }
    try {
      return requireStringKeyMap(decoded, 'body');
    } on FormatException catch (error) {
      throw ValidationError(error.message);
    }
  }

  shelf.Response _jsonResponse(
    Map<String, Object?> payload, {
    int statusCode = HttpStatus.ok,
  }) {
    return shelf.Response(
      statusCode,
      body: jsonEncode(payload),
      headers: const <String, String>{
        'content-type': 'application/json; charset=utf-8',
        'cache-control': 'no-store',
      },
    );
  }

  static String _requireString(Map<String, Object?> json, String key) {
    final value = json[key];
    if (value is! String) {
      throw ValidationError('Field "$key" must be a string.');
    }
    return value;
  }

  static String? _optionalString(Map<String, Object?> json, String key) {
    final value = json[key];
    if (value == null) {
      return null;
    }
    if (value is! String) {
      throw ValidationError('Field "$key" must be a string.');
    }
    return value;
  }

  static int? _optionalInt(Map<String, Object?> json, String key) {
    final value = json[key];
    if (value == null) {
      return null;
    }
    if (value is! int) {
      throw ValidationError('Field "$key" must be an integer.');
    }
    return value;
  }

  static Map<String, Object?> _optionalObjectMap(
    Map<String, Object?> json,
    String key,
  ) {
    final value = json[key];
    if (value == null) {
      return const <String, Object?>{};
    }
    try {
      return requireStringKeyMap(value, key);
    } on FormatException catch (error) {
      throw ValidationError(error.message);
    }
  }
}
