import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_core/uniseerr_core.dart';

import '../services/auth_service.dart';
import '../services/metadata_extension_service.dart';
import 'route_registry.dart';

/// Registers administrator-only metadata extension repository, install, Trust
/// Gate approval, flag toggle, redacted settings, removal, and restore routes.
void registerExtensionRoutes(
  RouteRegistry routes, {
  required AuthService authService,
  required MetadataExtensionService metadataExtensionService,
}) {
  routes.get('/api/v1/extensions', (shelf.Request request) async {
    authService.requireAdmin(authRequestContextFromShelf(request));
    return jsonResponse(await metadataExtensionService.listAll());
  });

  routes.get('/api/v1/extensions/repos', (shelf.Request request) async {
    authService.requireAdmin(authRequestContextFromShelf(request));
    return jsonResponse(<String, Object?>{
      'items': await metadataExtensionService.listRepositories(),
    });
  });

  routes.post('/api/v1/extensions/repos', (shelf.Request request) async {
    authService.requireAdmin(authRequestContextFromShelf(request));
    final body = await readJsonObject(request);
    final name = body['name'];
    final url = body['url'] ?? body['indexUrl'];
    if (name is! String || name.trim().isEmpty) {
      throw const ValidationError('Field "name" must be a non-empty string.');
    }
    if (url is! String || url.trim().isEmpty) {
      throw const ValidationError('Field "url" must be a non-empty string.');
    }
    final rawEnabled = body['enabled'];
    if (rawEnabled != null && rawEnabled is! bool) {
      throw const ValidationError('Field "enabled" must be a boolean.');
    }
    final repo = await metadataExtensionService.addRepository(
      name: name,
      url: url,
      enabled: rawEnabled as bool? ?? true,
      id: body['id'] is String ? body['id'] as String : null,
    );
    return jsonResponse(repo, statusCode: 201);
  });

  routes.post('/api/v1/extensions/repos/<id>/sync', (
    shelf.Request request,
    String id,
  ) async {
    authService.requireAdmin(authRequestContextFromShelf(request));
    final result = await metadataExtensionService.syncRepository(
      decodePathParam(id, 'id'),
    );
    return jsonResponse(result);
  });

  routes.delete('/api/v1/extensions/repos/<id>', (
    shelf.Request request,
    String id,
  ) async {
    authService.requireAdmin(authRequestContextFromShelf(request));
    await metadataExtensionService.deleteRepository(decodePathParam(id, 'id'));
    return noContentResponse();
  });

  routes.post('/api/v1/extensions/install', (shelf.Request request) async {
    authService.requireAdmin(authRequestContextFromShelf(request));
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
    );
    return jsonResponse(installed, statusCode: 201);
  });

  routes.post('/api/v1/extensions/restore-builtins', (
    shelf.Request request,
  ) async {
    authService.requireAdmin(authRequestContextFromShelf(request));
    final restored = await metadataExtensionService.restoreBuiltins();
    return jsonResponse(restored);
  });

  routes.post('/api/v1/extensions/<id>/approve', (
    shelf.Request request,
    String id,
  ) async {
    authService.requireAdmin(authRequestContextFromShelf(request));
    final body = await readJsonObject(request);
    final expectedSha256 = body['expectedSha256'];
    if (expectedSha256 is! String || expectedSha256.trim().isEmpty) {
      throw const ValidationError(
        'Field "expectedSha256" must be a non-empty string.',
      );
    }
    final approved = await metadataExtensionService.approveExtension(
      decodePathParam(id, 'id'),
      expectedSha256: expectedSha256,
    );
    return jsonResponse(approved);
  });

  routes.patch('/api/v1/extensions/<id>', (
    shelf.Request request,
    String id,
  ) async {
    authService.requireAdmin(authRequestContextFromShelf(request));
    final body = await readJsonObject(request);
    final rawEnabled = body['enabled'];
    if (rawEnabled != null && rawEnabled is! bool) {
      throw const ValidationError('Field "enabled" must be a boolean.');
    }
    final rawShowInDiscover = body['showInDiscover'];
    if (rawShowInDiscover != null && rawShowInDiscover is! bool) {
      throw const ValidationError('Field "showInDiscover" must be a boolean.');
    }
    final updated = await metadataExtensionService.updateExtension(
      decodePathParam(id, 'id'),
      enabled: rawEnabled as bool?,
      showInDiscover: rawShowInDiscover as bool?,
    );
    return jsonResponse(updated);
  });

  routes.get('/api/v1/extensions/<id>/settings', (
    shelf.Request request,
    String id,
  ) async {
    authService.requireAdmin(authRequestContextFromShelf(request));
    return jsonResponse(
      await metadataExtensionService.getExtensionSettings(
        decodePathParam(id, 'id'),
      ),
    );
  });

  routes.put('/api/v1/extensions/<id>/settings', (
    shelf.Request request,
    String id,
  ) async {
    authService.requireAdmin(authRequestContextFromShelf(request));
    final body = await readJsonObject(request);
    return jsonResponse(
      await metadataExtensionService.updateExtensionSettings(
        decodePathParam(id, 'id'),
        body,
      ),
    );
  });

  routes.delete('/api/v1/extensions/<id>', (
    shelf.Request request,
    String id,
  ) async {
    authService.requireAdmin(authRequestContextFromShelf(request));
    await metadataExtensionService.removeExtension(decodePathParam(id, 'id'));
    return noContentResponse();
  });
}
