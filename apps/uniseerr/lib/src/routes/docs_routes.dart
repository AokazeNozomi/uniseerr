import 'package:uniseerr_core/uniseerr_core.dart';

import 'route_registry.dart';

/// Single authoritative UniSeerr API/application version constant.
const String uniseerrVersion = '1.8.0';

/// Registers `/healthz`, authenticated zero-CDN `/api-docs`, and allowlisted
/// authenticated `/swagger-ui/<file>` assets.
void registerDocsRoutes(
  RouteRegistry routes, {
  required String openApiPath,
  String? staticDir,
}) {
  final swaggerDocs = SwaggerDocsHandler(
    title: 'UniSeerr API Documentation',
    openApiSpecPath: openApiPath,
    staticDirectory: staticDir,
    docExpansion: 'list',
  );

  routes
    ..addPublic(
      'GET',
      '/healthz',
      (_) => jsonResponse(200, const <String, Object?>{
        'status': 'ok',
        'version': uniseerrVersion,
      }),
    )
    ..addAuth('GET', '/api-docs', (_, _) => swaggerDocs.htmlResponse())
    ..addAuth(
      'GET',
      '/api-docs/swagger-init.js',
      (_, _) => swaggerDocs.initScriptResponse(),
    )
    ..addAuth(
      'GET',
      '/api-docs/openapi.yaml',
      (_, _) => swaggerDocs.openApiResponse(),
    )
    ..addAuth1(
      'GET',
      '/swagger-ui/<file>',
      (_, _, file) => swaggerDocs.assetResponse(file),
    );
}
