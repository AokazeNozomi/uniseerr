import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:shelf/shelf.dart' as shelf;

import '../../errors/domain_errors.dart';
import '../../files/path_safety.dart';
import '../http/http_json.dart';
import '../http/route_registry.dart';

const Map<String, String> _swaggerUiAssetContentTypes = <String, String>{
  'swagger-ui.css': 'text/css; charset=utf-8',
  'swagger-ui-bundle.js': 'application/javascript; charset=utf-8',
};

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

String _buildSwaggerDocsHtml(String appName) {
  final escapedAppName = const HtmlEscape().convert(appName);
  return '''<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>$escapedAppName API Docs</title>
  <link rel="stylesheet" href="/swagger-ui/swagger-ui.css" />
</head>
<body>
  <div id="swagger-ui"></div>
  <script src="/swagger-ui/swagger-ui-bundle.js"></script>
  <script src="/api-docs/swagger-init.js"></script>
</body>
</html>
''';
}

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
  final docsHtml = _buildSwaggerDocsHtml(appName);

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
    return shelf.Response.ok(
      docsHtml,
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

  String? cachedOpenApiYaml;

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
    var content = cachedOpenApiYaml;
    if (content == null) {
      final candidatePath = openApiSpecPath ?? 'docs/api/openapi.yaml';
      final specFile = File(candidatePath);
      if (!await specFile.exists()) {
        throw const NotFoundError('OpenAPI specification file was not found.');
      }
      content = await specFile.readAsString();
      cachedOpenApiYaml = content;
    }
    return shelf.Response.ok(
      content,
      headers: const <String, String>{
        'content-type': 'application/yaml; charset=utf-8',
        'cache-control': 'no-store',
      },
    );
  });

  registry.addProtected1('GET', '/swagger-ui/<file>', (
    shelf.Request request,
    String file,
  ) async {
    final contentType = _swaggerUiAssetContentTypes[file];
    if (contentType == null) {
      throw const NotFoundError('Swagger UI asset was not found.');
    }
    if (staticDirectory == null || staticDirectory.trim().isEmpty) {
      throw const NotFoundError('Swagger UI asset was not found.');
    }
    final swaggerRoot = Directory(path.join(staticDirectory, 'swagger-ui'));
    if (!await swaggerRoot.exists()) {
      throw const NotFoundError('Swagger UI asset was not found.');
    }
    final assetPath = resolvePathWithinRoot(swaggerRoot, file);
    final entityType = await FileSystemEntity.type(
      assetPath,
      followLinks: false,
    );
    if (entityType != FileSystemEntityType.file) {
      throw const NotFoundError('Swagger UI asset was not found.');
    }
    final bytes = await File(assetPath).readAsBytes();
    return shelf.Response.ok(
      bytes,
      headers: <String, String>{
        'content-type': contentType,
        'cache-control': 'no-store',
        'x-content-type-options': 'nosniff',
      },
    );
  });
}
