import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:shelf/shelf.dart' as shelf;

import '../errors/domain_errors.dart';
import '../files/path_safety.dart';
import '../http/http_json.dart';

/// Strict allowlist of local Swagger UI static asset filenames and MIME types.
const Map<String, String> swaggerUiAssetContentTypes = <String, String>{
  'swagger-ui.css': 'text/css; charset=utf-8',
  'swagger-ui-bundle.js': 'application/javascript; charset=utf-8',
};

/// Builds a zero-CDN Swagger UI HTML document with an HTML-escaped [title].
String buildSwaggerDocsHtml({required String title}) {
  final escapedTitle = const HtmlEscape().convert(title);
  return '''<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>$escapedTitle</title>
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

/// Builds the initialization JavaScript loaded by Swagger UI.
String buildSwaggerInitScript({
  String openApiUrl = '/api-docs/openapi.yaml',
  String? docExpansion,
}) {
  final encodedUrl = jsonEncode(openApiUrl);
  final expansionLine = docExpansion == null
      ? ''
      : ',\n      docExpansion: ${jsonEncode(docExpansion)}';
  return '''window.addEventListener('DOMContentLoaded', () => {
  if (typeof window.SwaggerUIBundle === 'function') {
    window.SwaggerUIBundle({
      url: $encodedUrl,
      dom_id: '#swagger-ui',
      deepLinking: true,
      validatorUrl: null,
      persistAuthorization: false$expansionLine
    });
  }
});
''';
}

/// Shared zero-CDN Swagger UI and cached OpenAPI YAML response handler.
final class SwaggerDocsHandler {
  SwaggerDocsHandler({
    required String title,
    this.staticDirectory,
    this.openApiYamlOverride,
    this.openApiSpecPath = 'docs/api/openapi.yaml',
    String openApiUrl = '/api-docs/openapi.yaml',
    String? docExpansion,
  }) : _docsHtml = buildSwaggerDocsHtml(title: title),
       _initScript = buildSwaggerInitScript(
         openApiUrl: openApiUrl,
         docExpansion: docExpansion,
       );

  final String? staticDirectory;
  final String? openApiYamlOverride;
  final String openApiSpecPath;
  final String _docsHtml;
  final String _initScript;
  String? _cachedOpenApiYaml;

  /// Returns the zero-CDN Swagger UI HTML page.
  shelf.Response htmlResponse() {
    return shelf.Response.ok(
      _docsHtml,
      headers: const <String, String>{
        'content-type': 'text/html; charset=utf-8',
        'cache-control': 'no-store',
      },
    );
  }

  /// Returns the Swagger UI bootstrap script.
  shelf.Response initScriptResponse() {
    return shelf.Response.ok(
      _initScript,
      headers: const <String, String>{
        'content-type': 'application/javascript; charset=utf-8',
        'cache-control': 'no-store',
      },
    );
  }

  /// Loads and caches the OpenAPI YAML document, preferring
  /// [openApiYamlOverride] when configured.
  Future<String> loadOpenApiYaml() async {
    final override = openApiYamlOverride;
    if (override != null) {
      return override;
    }
    final cached = _cachedOpenApiYaml;
    if (cached != null) {
      return cached;
    }
    final specFile = File(openApiSpecPath);
    if (!await specFile.exists()) {
      throw const NotFoundError('OpenAPI specification file was not found.');
    }
    final content = await specFile.readAsString();
    _cachedOpenApiYaml = content;
    return content;
  }

  /// Returns the cached OpenAPI YAML specification response.
  Future<shelf.Response> openApiResponse() async {
    final content = await loadOpenApiYaml();
    return shelf.Response.ok(
      content,
      headers: const <String, String>{
        'content-type': 'application/yaml; charset=utf-8',
        'cache-control': 'no-store',
      },
    );
  }

  /// Serves an allowlisted local Swagger UI static asset safely within
  /// `<staticDirectory>/swagger-ui` without following escaping symlinks.
  Future<shelf.Response> assetResponse(String rawFile) async {
    final decoded = decodeRouteParam(rawFile, 'file');
    final contentType = swaggerUiAssetContentTypes[decoded];
    if (contentType == null) {
      throw const NotFoundError('Swagger UI asset was not found.');
    }
    final rootDirectory = staticDirectory;
    if (rootDirectory == null || rootDirectory.trim().isEmpty) {
      throw const NotFoundError('Swagger UI asset was not found.');
    }
    final swaggerRoot = Directory(path.join(rootDirectory, 'swagger-ui'));
    if (!await swaggerRoot.exists()) {
      throw const NotFoundError('Swagger UI asset was not found.');
    }
    final assetPath = await resolvePathWithinRootAsync(swaggerRoot, decoded);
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
  }
}
