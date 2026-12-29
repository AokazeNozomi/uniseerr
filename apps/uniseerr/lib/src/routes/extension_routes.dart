import 'package:uniseerr_core/uniseerr_core.dart';

import '../services/metadata_extension_service.dart';
import 'route_registry.dart';

/// Registers administrator-only metadata extension repository, install, Trust
/// Gate approval, flag toggle, redacted settings, removal, and restore routes.
void registerExtensionRoutes(
  RouteRegistry routes, {
  required MetadataExtensionService metadataExtensionService,
}) {
  routes
    ..addAdmin(
      'GET',
      '/api/v1/extensions',
      (_, auth) async => jsonResponse(
        200,
        await metadataExtensionService.listAll(
          allowAdult: auth.effectiveAllowAdult,
        ),
      ),
    )
    ..addAdmin(
      'GET',
      '/api/v1/extensions/repos',
      (_, auth) async => jsonResponse(200, <String, Object?>{
        'items': await metadataExtensionService.listRepositories(
          allowAdult: auth.effectiveAllowAdult,
        ),
      }),
    )
    ..addAdmin('POST', '/api/v1/extensions/repos', (request, auth) async {
      final body = await readJsonObject(request);
      final rawName = body['name'];
      final url = body['url'] ?? body['indexUrl'];
      if (rawName != null && rawName is! String) {
        throw const ValidationError('Field "name" must be a string.');
      }
      if (url is! String || url.trim().isEmpty) {
        throw const ValidationError('Field "url" must be a non-empty string.');
      }
      final rawEnabled = body['enabled'];
      if (rawEnabled != null && rawEnabled is! bool) {
        throw const ValidationError('Field "enabled" must be a boolean.');
      }
      final repo = await metadataExtensionService.addRepository(
        name: rawName as String?,
        url: url,
        enabled: rawEnabled as bool? ?? true,
        id: body['id'] is String ? body['id'] as String : null,
        allowAdult: auth.effectiveAllowAdult,
      );
      return jsonResponse(201, repo);
    })
    ..addAdmin1('POST', '/api/v1/extensions/repos/<id>/sync', (
      _,
      auth,
      id,
    ) async {
      final result = await metadataExtensionService.syncRepository(
        decodeRouteParam(id, 'id'),
        allowAdult: auth.effectiveAllowAdult,
      );
      return jsonResponse(200, result);
    })
    ..addAdmin1('DELETE', '/api/v1/extensions/repos/<id>', (_, _, id) async {
      await metadataExtensionService.deleteRepository(
        decodeRouteParam(id, 'id'),
      );
      return noContentResponse();
    })
    ..addAdmin('POST', '/api/v1/extensions/install', (request, auth) async {
      final body = await readJsonObject(request);
      final rawExtensionId = body['extensionId'] ?? body['id'];
      if (rawExtensionId is! String || rawExtensionId.trim().isEmpty) {
        throw const ValidationError(
          'Field "extensionId" must be a non-empty string.',
        );
      }
      final rawRepoId = body['repoId'];
      if (rawRepoId != null && rawRepoId is! String) {
        throw const ValidationError('Field "repoId" must be a string.');
      }
      final installed = await metadataExtensionService.installFromRepo(
        repoId: rawRepoId as String?,
        extensionId: rawExtensionId,
        allowAdult: auth.effectiveAllowAdult,
      );
      return jsonResponse(201, installed);
    })
    ..addAdmin('POST', '/api/v1/extensions/restore-builtins', (_, auth) async {
      final restored = await metadataExtensionService.restoreBuiltins(
        allowAdult: auth.effectiveAllowAdult,
      );
      return jsonResponse(200, restored);
    })
    ..addAdmin1('POST', '/api/v1/extensions/<id>/approve', (
      request,
      auth,
      id,
    ) async {
      final body = await readJsonObject(request);
      final expectedSha256 = body['expectedSha256'];
      if (expectedSha256 is! String || expectedSha256.trim().isEmpty) {
        throw const ValidationError(
          'Field "expectedSha256" must be a non-empty string.',
        );
      }
      final approved = await metadataExtensionService.approveExtension(
        decodeRouteParam(id, 'id'),
        expectedSha256: expectedSha256,
        allowAdult: auth.effectiveAllowAdult,
      );
      return jsonResponse(200, approved);
    })
    ..addAdmin1('PATCH', '/api/v1/extensions/<id>', (request, auth, id) async {
      final body = await readJsonObject(request);
      final rawEnabled = body['enabled'];
      if (rawEnabled != null && rawEnabled is! bool) {
        throw const ValidationError('Field "enabled" must be a boolean.');
      }
      final rawShowInDiscover = body['showInDiscover'];
      if (rawShowInDiscover != null && rawShowInDiscover is! bool) {
        throw const ValidationError(
          'Field "showInDiscover" must be a boolean.',
        );
      }
      final hasUseProxy = body.containsKey('useProxy');
      final rawUseProxy = body['useProxy'];
      if (hasUseProxy && rawUseProxy != null && rawUseProxy is! bool) {
        throw const ValidationError(
          'Field "useProxy" must be a boolean or null.',
        );
      }
      final updated = await metadataExtensionService.updateExtension(
        decodeRouteParam(id, 'id'),
        enabled: rawEnabled as bool?,
        showInDiscover: rawShowInDiscover as bool?,
        useProxy: rawUseProxy as bool?,
        clearUseProxy: hasUseProxy && rawUseProxy == null,
        allowAdult: auth.effectiveAllowAdult,
      );
      return jsonResponse(200, updated);
    })
    ..addAdmin1('POST', '/api/v1/extensions/<id>/auth/login', (
      request,
      auth,
      id,
    ) async {
      final body = await readJsonObject(request);
      final result = await metadataExtensionService.loginExtension(
        decodeRouteParam(id, 'id'),
        body,
        allowAdult: auth.effectiveAllowAdult,
      );
      return jsonResponse(result['ok'] == true ? 200 : 422, result);
    })
    ..addAdmin1('POST', '/api/v1/extensions/<id>/auth/logout', (
      _,
      auth,
      id,
    ) async {
      final result = await metadataExtensionService.logoutExtension(
        decodeRouteParam(id, 'id'),
        allowAdult: auth.effectiveAllowAdult,
      );
      return jsonResponse(200, result);
    })
    ..addAdmin1(
      'GET',
      '/api/v1/extensions/<id>/settings',
      (_, auth, id) async => jsonResponse(
        200,
        await metadataExtensionService.getExtensionSettings(
          decodeRouteParam(id, 'id'),
          allowAdult: auth.effectiveAllowAdult,
        ),
      ),
    )
    ..addAdmin1('PUT', '/api/v1/extensions/<id>/settings', (
      request,
      auth,
      id,
    ) async {
      final body = await readJsonObject(request);
      return jsonResponse(
        200,
        await metadataExtensionService.updateExtensionSettings(
          decodeRouteParam(id, 'id'),
          body,
          allowAdult: auth.effectiveAllowAdult,
        ),
      );
    })
    ..addAdmin1('DELETE', '/api/v1/extensions/<id>', (_, auth, id) async {
      await metadataExtensionService.removeExtension(
        decodeRouteParam(id, 'id'),
        allowAdult: auth.effectiveAllowAdult,
      );
      return noContentResponse();
    });
}
