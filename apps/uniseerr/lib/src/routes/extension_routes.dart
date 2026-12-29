import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/adult_policy.dart';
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
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final allowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: auth.serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    return jsonResponse(
      await metadataExtensionService.listAll(allowAdult: allowAdult),
    );
  });

  routes.get('/api/v1/extensions/repos', (shelf.Request request) async {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final allowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: auth.serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    return jsonResponse(<String, Object?>{
      'items': await metadataExtensionService.listRepositories(
        allowAdult: allowAdult,
      ),
    });
  });

  routes.post('/api/v1/extensions/repos', (shelf.Request request) async {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final allowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: auth.serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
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
      allowAdult: allowAdult,
    );
    return jsonResponse(repo, statusCode: 201);
  });

  routes.post('/api/v1/extensions/repos/<id>/sync', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final allowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: auth.serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    final result = await metadataExtensionService.syncRepository(
      decodePathParam(id, 'id'),
      allowAdult: allowAdult,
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
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final allowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: auth.serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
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
      allowAdult: allowAdult,
    );
    return jsonResponse(installed, statusCode: 201);
  });

  routes.post('/api/v1/extensions/restore-builtins', (
    shelf.Request request,
  ) async {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final allowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: auth.serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    final restored = await metadataExtensionService.restoreBuiltins(
      allowAdult: allowAdult,
    );
    return jsonResponse(restored);
  });

  routes.post('/api/v1/extensions/<id>/approve', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final allowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: auth.serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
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
      allowAdult: allowAdult,
    );
    return jsonResponse(approved);
  });

  routes.patch('/api/v1/extensions/<id>', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final allowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: auth.serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    final body = await readJsonObject(request);
    final rawEnabled = body['enabled'];
    if (rawEnabled != null && rawEnabled is! bool) {
      throw const ValidationError('Field "enabled" must be a boolean.');
    }
    final rawShowInDiscover = body['showInDiscover'];
    if (rawShowInDiscover != null && rawShowInDiscover is! bool) {
      throw const ValidationError('Field "showInDiscover" must be a boolean.');
    }
    final hasUseProxy = body.containsKey('useProxy');
    final rawUseProxy = body['useProxy'];
    if (hasUseProxy && rawUseProxy != null && rawUseProxy is! bool) {
      throw const ValidationError(
        'Field "useProxy" must be a boolean or null.',
      );
    }
    final updated = await metadataExtensionService.updateExtension(
      decodePathParam(id, 'id'),
      enabled: rawEnabled as bool?,
      showInDiscover: rawShowInDiscover as bool?,
      useProxy: rawUseProxy as bool?,
      clearUseProxy: hasUseProxy && rawUseProxy == null,
      allowAdult: allowAdult,
    );
    return jsonResponse(updated);
  });

  routes.post('/api/v1/extensions/<id>/auth/login', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final allowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: auth.serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    final body = await readJsonObject(request);
    final result = await metadataExtensionService.loginExtension(
      decodePathParam(id, 'id'),
      body,
      allowAdult: allowAdult,
    );
    return jsonResponse(result, statusCode: result['ok'] == true ? 200 : 422);
  });

  routes.post('/api/v1/extensions/<id>/auth/logout', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final allowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: auth.serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    final result = await metadataExtensionService.logoutExtension(
      decodePathParam(id, 'id'),
      allowAdult: allowAdult,
    );
    return jsonResponse(result);
  });

  routes.get('/api/v1/extensions/<id>/settings', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final allowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: auth.serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    return jsonResponse(
      await metadataExtensionService.getExtensionSettings(
        decodePathParam(id, 'id'),
        allowAdult: allowAdult,
      ),
    );
  });

  routes.put('/api/v1/extensions/<id>/settings', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final allowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: auth.serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    final body = await readJsonObject(request);
    return jsonResponse(
      await metadataExtensionService.updateExtensionSettings(
        decodePathParam(id, 'id'),
        body,
        allowAdult: allowAdult,
      ),
    );
  });

  routes.delete('/api/v1/extensions/<id>', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final allowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: auth.serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    await metadataExtensionService.removeExtension(
      decodePathParam(id, 'id'),
      allowAdult: allowAdult,
    );
    return noContentResponse();
  });
}
