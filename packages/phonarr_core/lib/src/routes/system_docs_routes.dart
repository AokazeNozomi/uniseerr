import 'dart:io';

import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import '../config/phonarr_config.dart';
import '../services/fulfillment_service.dart';
import 'http_json.dart';
import 'route_registry.dart';

const String _swaggerDocsHtml = '''<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>Phonarr API Docs</title>
  <link rel="stylesheet" href="/swagger-ui/swagger-ui.css" />
</head>
<body>
  <div id="swagger-ui"></div>
  <script src="/swagger-ui/swagger-ui-bundle.js"></script>
  <script src="/api-docs/swagger-init.js"></script>
</body>
</html>
''';

const String _swaggerInitScript =
    '''window.addEventListener('DOMContentLoaded', () => {
  if (typeof window.SwaggerUIBundle === 'function') {
    window.SwaggerUIBundle({
      url: '/api-docs/openapi.yaml',
      dom_id: '#swagger-ui',
      deepLinking: true,
      validatorUrl: null,
      persistAuthorization: false
    });
  }
});
''';

/// Registers health check, Fulfillment system status, redacted summary, and
/// authenticated zero-CDN Swagger UI routes.
void registerSystemDocsRoutes({
  required RouteRegistry registry,
  required PhonarrConfig config,
  required FulfillmentService fulfillmentService,
  String? openApiYamlOverride,
  String? openApiSpecPath,
}) {
  registry.addPublic('GET', '/healthz', (shelf.Request request) {
    return jsonResponse(200, const <String, Object?>{'ok': true});
  });

  registry.addProtected('GET', '/api/v1/system/status', (
    shelf.Request request,
  ) async {
    return jsonResponse(
      200,
      (await fulfillmentService.getSystemStatus()).toJson(),
    );
  });

  registry.addProtected('GET', '/api/v1/system/summary', (
    shelf.Request request,
  ) {
    return jsonResponse(200, config.toRedactedSummary());
  });

  registry.addProtected('GET', '/api-docs', (shelf.Request request) {
    return shelf.Response.ok(
      _swaggerDocsHtml,
      headers: const <String, String>{
        'content-type': 'text/html; charset=utf-8',
        'cache-control': 'no-store',
      },
    );
  });

  registry.addProtected('GET', '/api-docs/swagger-init.js', (
    shelf.Request request,
  ) {
    return shelf.Response.ok(
      _swaggerInitScript,
      headers: const <String, String>{
        'content-type': 'application/javascript; charset=utf-8',
        'cache-control': 'no-store',
      },
    );
  });

  registry.addProtected('GET', '/api-docs/openapi.yaml', (
    shelf.Request request,
  ) async {
    final override = openApiYamlOverride;
    if (override != null) {
      return shelf.Response.ok(
        override,
        headers: const <String, String>{
          'content-type': 'application/yaml; charset=utf-8',
          'cache-control': 'no-store',
        },
      );
    }
    final candidatePath = openApiSpecPath ?? 'docs/api/openapi.yaml';
    final specFile = File(candidatePath);
    if (!await specFile.exists()) {
      throw const NotFoundError('OpenAPI specification file was not found.');
    }
    final content = await specFile.readAsString();
    return shelf.Response.ok(
      content,
      headers: const <String, String>{
        'content-type': 'application/yaml; charset=utf-8',
        'cache-control': 'no-store',
      },
    );
  });
}
