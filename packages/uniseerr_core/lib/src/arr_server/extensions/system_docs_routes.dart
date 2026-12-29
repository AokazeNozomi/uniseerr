import 'dart:async';

import 'package:shelf/shelf.dart' as shelf;

import '../../openapi/swagger_docs_handler.dart';
import '../http/http_json.dart';
import '../http/route_registry.dart';

/// Registers health check, Fulfillment system status, redacted configuration
/// summary, and authenticated zero-CDN Swagger UI routes for an `*arr` server.
void registerArrSystemDocsRoutes({
  required String appName,
  required RouteRegistry registry,
  required FutureOr<Map<String, Object?>> Function() systemStatusProvider,
  required Map<String, Object?> Function() summaryProvider,
  String? staticDirectory,
  String? openApiYamlOverride,
  String? openApiSpecPath,
}) {
  final docsHandler = SwaggerDocsHandler(
    title: '$appName API Docs',
    staticDirectory: staticDirectory,
    openApiYamlOverride: openApiYamlOverride,
    openApiSpecPath: openApiSpecPath ?? 'docs/api/openapi.yaml',
  );

  registry.addPublic('GET', '/healthz', (shelf.Request request) {
    return jsonResponse(200, const <String, Object?>{'ok': true});
  });

  registry.addProtected('GET', '/api/v1/system/status', (
    shelf.Request request,
  ) async {
    return jsonResponse(200, await systemStatusProvider());
  }, allowApiKey: true);

  registry.addProtected('GET', '/api/v1/system/summary', (
    shelf.Request request,
  ) {
    return jsonResponse(200, summaryProvider());
  });

  registry.addProtected('GET', '/api-docs', (shelf.Request request) {
    return docsHandler.htmlResponse();
  });

  registry.addProtected('GET', '/api-docs/swagger-init.js', (
    shelf.Request request,
  ) {
    return docsHandler.initScriptResponse();
  });

  registry.addProtected('GET', '/api-docs/openapi.yaml', (
    shelf.Request request,
  ) {
    return docsHandler.openApiResponse();
  });

  registry.addProtected1('GET', '/swagger-ui/<file>', (
    shelf.Request request,
    String file,
  ) {
    return docsHandler.assetResponse(file);
  });
}
