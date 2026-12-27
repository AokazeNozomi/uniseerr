import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_core/uniseerr_core.dart';

import '../services/auth_service.dart';
import 'route_registry.dart';

const Set<String> _allowedSwaggerUiFiles = <String>{
  'swagger-ui.css',
  'swagger-ui-bundle.js',
};

const String _swaggerHtml = '''<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>UniSeerr API Documentation</title>
  <link rel="stylesheet" href="/swagger-ui/swagger-ui.css" />
</head>
<body>
  <div id="swagger-ui"></div>
  <script src="/swagger-ui/swagger-ui-bundle.js"></script>
  <script src="/api-docs/swagger-init.js"></script>
</body>
</html>
''';

const String _swaggerInitJs =
    '''window.addEventListener('DOMContentLoaded', function () {
  window.ui = SwaggerUIBundle({
    url: '/api-docs/openapi.yaml',
    dom_id: '#swagger-ui',
    deepLinking: true,
    validatorUrl: null,
    persistAuthorization: false,
    docExpansion: 'list'
  });
});
''';

/// Registers `/healthz`, authenticated zero-CDN `/api-docs`, and allowlisted
/// authenticated `/swagger-ui/<file>` assets.
void registerDocsRoutes(
  RouteRegistry routes, {
  required AuthService authService,
  required String openApiPath,
  String? staticDir,
}) {
  routes.get('/healthz', (shelf.Request request) {
    return jsonResponse(<String, Object?>{'status': 'ok', 'version': '1.1.0'});
  });

  routes.get('/api-docs', (shelf.Request request) {
    authService.requireAuth(authRequestContextFromShelf(request));
    return shelf.Response.ok(
      _swaggerHtml,
      headers: const <String, Object>{
        'content-type': 'text/html; charset=utf-8',
        'cache-control': 'no-store',
      },
    );
  });

  routes.get('/api-docs/swagger-init.js', (shelf.Request request) {
    authService.requireAuth(authRequestContextFromShelf(request));
    return shelf.Response.ok(
      _swaggerInitJs,
      headers: const <String, Object>{
        'content-type': 'application/javascript; charset=utf-8',
        'cache-control': 'no-store',
      },
    );
  });

  routes.get('/api-docs/openapi.yaml', (shelf.Request request) async {
    authService.requireAuth(authRequestContextFromShelf(request));
    final file = File(openApiPath);
    if (!await file.exists()) {
      throw const NotFoundError('OpenAPI specification file was not found.');
    }
    final content = await file.readAsString();
    return shelf.Response.ok(
      content,
      headers: const <String, Object>{
        'content-type': 'application/yaml; charset=utf-8',
        'cache-control': 'no-store',
      },
    );
  });

  routes.get('/swagger-ui/<file>', (shelf.Request request, String file) async {
    authService.requireAuth(authRequestContextFromShelf(request));
    final decoded = decodePathParam(file, 'file');
    if (!_allowedSwaggerUiFiles.contains(decoded)) {
      throw const NotFoundError('Swagger UI asset not found.');
    }
    if (staticDir == null || staticDir.trim().isEmpty) {
      throw const NotFoundError('Static asset directory is not configured.');
    }
    final assetFile = File(path.join(staticDir, 'swagger-ui', decoded));
    if (!await assetFile.exists()) {
      throw const NotFoundError('Swagger UI asset not found.');
    }
    final contentType = decoded.endsWith('.css')
        ? 'text/css; charset=utf-8'
        : 'application/javascript; charset=utf-8';
    return shelf.Response.ok(
      await assetFile.readAsBytes(),
      headers: <String, Object>{
        'content-type': contentType,
        'cache-control': 'no-store',
      },
    );
  });
}
