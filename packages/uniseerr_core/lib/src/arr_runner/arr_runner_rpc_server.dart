import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';

import '../errors/domain_errors.dart';
import '../fulfillment/media_stream_framing.dart';
import '../fulfillment/runner_rpc_models.dart';
import '../security/constant_time.dart';
import '../security/secret_redactor.dart';
import '../security/shelf_security_middleware.dart';
import 'host_policy.dart';
import 'runner_media_fetcher.dart';

/// Shared authenticated Runner RPC v1 HTTP server scaffolding for Inkarr and
/// Phonarr runner sidecars.
///
/// Always sets `server.autoCompress = false`, enforces constant-time
/// `X-Runner-Token` authentication on all routes except `GET /healthz`, applies
/// security headers and redacted domain error handling, and registers
/// `/healthz`, `POST /rpc/v1/artifacts/stage`,
/// `DELETE /rpc/v1/artifacts/<stagedId>`, `POST /rpc/v1/media/fetch`, and
/// `POST /rpc/v1/media/stream`.
final class ArrRunnerRpcServer {
  ArrRunnerRpcServer({
    required String runnerToken,
    required this.mediaFetcher,
    required this.onStageArtifact,
    required this.onDeleteArtifact,
    this.healthPayload,
    void Function(Router router)? registerRoutes,
    this.maxStageRequestBodyBytes = defaultMaxStageRequestBodyBytes,
    this.maxDefaultRequestBodyBytes = defaultMaxDefaultRequestBodyBytes,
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
    _handler = _buildHandler(registerRoutes);
  }

  static const String tokenHeaderName = 'x-runner-token';
  static const int defaultMaxStageRequestBodyBytes = 48 * 1024 * 1024;
  static const int defaultMaxDefaultRequestBodyBytes = 1024 * 1024;

  final String _runnerToken;
  final RunnerMediaFetcher mediaFetcher;
  final Future<StageArtifactResponse> Function(StageArtifactRequest request)
  onStageArtifact;
  final Future<void> Function(String stagedId) onDeleteArtifact;
  final FutureOr<Map<String, Object?>> Function()? healthPayload;
  final int maxStageRequestBodyBytes;
  final int maxDefaultRequestBodyBytes;
  final SecretRedactor _redactor;
  final Logger? _logger;

  late final shelf.Handler _handler;
  HttpServer? _server;

  /// Shelf handler for in-process testing or custom server mounting.
  shelf.Handler get handler => _handler;

  /// Whether the underlying HTTP server is currently bound and listening.
  bool get isRunning => _server != null;

  /// Binds and starts the HTTP server on [bindHost]:[port] with compression
  /// disabled (`autoCompress = false`).
  Future<HttpServer> start({
    required String bindHost,
    required int port,
  }) async {
    if (_server != null) {
      throw StateError('ArrRunnerRpcServer is already running.');
    }
    final server = await shelf_io.serve(_handler, bindHost, port);
    server.autoCompress = false;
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

  shelf.Handler _buildHandler(void Function(Router router)? registerRoutes) {
    final router = Router()
      ..get('/healthz', _handleHealth)
      ..post('/rpc/v1/artifacts/stage', _handleStageArtifact)
      ..delete('/rpc/v1/artifacts/<stagedId>', _handleDeleteArtifact)
      ..post('/rpc/v1/media/fetch', _handleFetchMedia)
      ..post('/rpc/v1/media/stream', _handleStreamMedia);
    registerRoutes?.call(router);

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
    final payload = healthPayload == null
        ? const <String, Object?>{'status': 'ok'}
        : await healthPayload!();
    return jsonResponse(payload);
  }

  Future<shelf.Response> _handleStageArtifact(shelf.Request request) async {
    final json = await readJsonBody(
      request,
      maxBytes: maxStageRequestBodyBytes,
    );
    final StageArtifactRequest stageRequest;
    try {
      stageRequest = StageArtifactRequest.fromJson(json);
    } on FormatException catch (error) {
      throw ValidationError(error.message);
    }
    final response = await onStageArtifact(stageRequest);
    return jsonResponse(response.toJson());
  }

  Future<shelf.Response> _handleDeleteArtifact(
    shelf.Request request,
    String stagedId,
  ) async {
    await onDeleteArtifact(stagedId);
    return jsonResponse(<String, Object?>{
      'deleted': true,
      'stagedId': stagedId,
    });
  }

  Future<RunnerFetchMediaRequest> _readFetchMediaRequest(
    shelf.Request request,
  ) async {
    final json = await readJsonBody(
      request,
      maxBytes: maxDefaultRequestBodyBytes,
    );
    try {
      return RunnerFetchMediaRequest.fromJson(json);
    } on FormatException catch (error) {
      throw ValidationError(error.message);
    }
  }

  Future<shelf.Response> _handleFetchMedia(shelf.Request request) async {
    final fetchRequest = await _readFetchMediaRequest(request);
    final response = await mediaFetcher.fetch(fetchRequest);
    return jsonResponse(response.toJson());
  }

  Future<shelf.Response> _handleStreamMedia(shelf.Request request) async {
    final fetchRequest = await _readFetchMediaRequest(request);
    final streamed = await mediaFetcher.fetchStream(fetchRequest);
    return shelf.Response.ok(
      _encodeFramedMediaStream(streamed.stream),
      headers: <String, String>{
        'content-type': 'application/octet-stream',
        'x-media-content-type': streamed.contentType,
        mediaStreamFramingHeader: mediaStreamFramingVersion,
        'cache-control': 'no-store',
        'x-content-type-options': 'nosniff',
        if (streamed.contentLength != null)
          mediaStreamContentLengthHeader: '${streamed.contentLength}',
      },
    );
  }

  Stream<List<int>> _encodeFramedMediaStream(Stream<List<int>> source) async* {
    var totalBytes = 0;
    try {
      await for (final chunk in source) {
        if (chunk.isEmpty) {
          continue;
        }
        totalBytes += chunk.length;
        for (final frame in encodeMediaStreamDataFrames(chunk)) {
          yield frame;
        }
      }
      yield encodeMediaStreamEndFrame(totalBytes);
    } on DomainError catch (error) {
      yield encodeMediaStreamErrorFrame(
        statusCode: error.statusCode,
        code: error.code,
        message: _redactor.redactString(error.message),
      );
    } catch (error, stackTrace) {
      _logger?.warning(
        'Unexpected error while streaming media: '
        '${_redactor.redactString(error.toString())}',
        null,
        stackTrace,
      );
      yield encodeMediaStreamErrorFrame(
        statusCode: HttpStatus.badGateway,
        code: 'upstream_error',
        message: 'Media stream failed.',
      );
    }
  }

  /// Reads a bounded `application/json` request body and validates that it
  /// decodes to a JSON object with string keys.
  static Future<Map<String, Object?>> readJsonBody(
    shelf.Request request, {
    int maxBytes = defaultMaxDefaultRequestBodyBytes,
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

  /// Encodes [payload] as a JSON `shelf.Response` with `no-store` caching.
  static shelf.Response jsonResponse(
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

  /// Returns the required string value for [key] or throws [ValidationError].
  static String requireString(Map<String, Object?> json, String key) {
    final value = json[key];
    if (value is! String) {
      throw ValidationError('Field "$key" must be a string.');
    }
    return value;
  }

  /// Returns the optional string value for [key] or throws [ValidationError].
  static String? optionalString(Map<String, Object?> json, String key) {
    final value = json[key];
    if (value == null) {
      return null;
    }
    if (value is! String) {
      throw ValidationError('Field "$key" must be a string.');
    }
    return value;
  }

  /// Returns the optional integer value for [key] or throws [ValidationError].
  static int? optionalInt(Map<String, Object?> json, String key) {
    final value = json[key];
    if (value == null) {
      return null;
    }
    if (value is! int) {
      throw ValidationError('Field "$key" must be an integer.');
    }
    return value;
  }

  /// Returns the optional string-keyed object map for [key] or throws
  /// [ValidationError].
  static Map<String, Object?> optionalObjectMap(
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
