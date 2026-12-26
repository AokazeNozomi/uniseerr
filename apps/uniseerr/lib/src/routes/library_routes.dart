import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import '../domain/media_identity.dart';
import '../services/auth_service.dart';
import '../services/library_sync_service.dart';
import '../services/portal_serializers.dart';
import 'discover_routes.dart';
import 'route_registry.dart';

/// Registers unified library sync, capability-gated fulfillment actions, and
/// sandboxed extras proxy routes.
void registerLibraryRoutes(
  RouteRegistry routes, {
  required AuthService authService,
  required LibrarySyncService librarySyncService,
}) {
  routes.get('/api/v1/library', (shelf.Request request) {
    final auth = authService.requireAuth(request);
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      authService.database,
      authService.config,
    );
    final query = request.url.queryParameters;
    final items = librarySyncService.listLibrary(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
      mediaType: MediaType.tryParse(query['mediaType']),
      instanceId: query['instanceId'],
    );
    return jsonResponse(<String, Object?>{'items': items});
  });

  routes.post('/api/v1/library/sync', (shelf.Request request) async {
    authService.requireAdmin(request);
    final summary = await librarySyncService.syncAll();
    return jsonResponse(summary);
  });

  routes.post(
    '/api/v1/library/<mediaType>/<providerId>/<externalId>/actions/<action>',
    (
      shelf.Request request,
      String mediaType,
      String providerId,
      String externalId,
      String action,
    ) async {
      final auth = authService.requireAuth(request);
      final serverAllowAdult = PortalSerializers.readServerAllowAdult(
        authService.database,
        authService.config,
      );
      final parameters = await readJsonObject(request);
      final mediaId = CanonicalMediaId(
        mediaType: PortalSerializers.parseMediaType(
          decodePathParam(mediaType, 'mediaType'),
        ),
        providerId: decodePathParam(providerId, 'providerId').toLowerCase(),
        externalId: decodePathParam(externalId, 'externalId'),
      );
      final result = await librarySyncService.runAction(
        mediaId: mediaId,
        action: decodePathParam(action, 'action'),
        parameters: parameters,
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: auth.user.allowAdult,
      );
      return jsonResponse(result);
    },
  );

  routes.get(
    '/api/v1/library/<mediaType>/<providerId>/<externalId>/extras/file',
    (
      shelf.Request request,
      String mediaType,
      String providerId,
      String externalId,
    ) async {
      final auth = authService.requireAuth(request);
      final serverAllowAdult = PortalSerializers.readServerAllowAdult(
        authService.database,
        authService.config,
      );
      final assetId =
          request.url.queryParameters['id'] ??
          request.url.queryParameters['asset'] ??
          '';
      if (assetId.isEmpty) {
        throw const ValidationError('Query parameter "id" is required.');
      }
      final mediaId = CanonicalMediaId(
        mediaType: PortalSerializers.parseMediaType(
          decodePathParam(mediaType, 'mediaType'),
        ),
        providerId: decodePathParam(providerId, 'providerId').toLowerCase(),
        externalId: decodePathParam(externalId, 'externalId'),
      );
      final asset = await librarySyncService.fetchExtraFile(
        mediaId: mediaId,
        assetId: assetId,
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: auth.user.allowAdult,
      );
      return _extraFileResponse(asset);
    },
  );

  routes.get('/api/v1/library/<mediaType>/<providerId>/<externalId>/extras', (
    shelf.Request request,
    String mediaType,
    String providerId,
    String externalId,
  ) async {
    final auth = authService.requireAuth(request);
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      authService.database,
      authService.config,
    );
    final mediaId = CanonicalMediaId(
      mediaType: PortalSerializers.parseMediaType(
        decodePathParam(mediaType, 'mediaType'),
      ),
      providerId: decodePathParam(providerId, 'providerId').toLowerCase(),
      externalId: decodePathParam(externalId, 'externalId'),
    );
    final items = await librarySyncService.listExtras(
      mediaId: mediaId,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    return jsonResponse(<String, Object?>{'items': items});
  });

  routes.post('/api/v1/library/<itemKey>/hydrate', (
    shelf.Request request,
    String itemKey,
  ) async {
    return _handleCompositeAction(
      request,
      itemKey: itemKey,
      action: 'hydrate',
      authService: authService,
      librarySyncService: librarySyncService,
    );
  });

  routes.post('/api/v1/library/<itemKey>/subtitles', (
    shelf.Request request,
    String itemKey,
  ) async {
    return _handleCompositeAction(
      request,
      itemKey: itemKey,
      action: 'subtitles',
      authService: authService,
      librarySyncService: librarySyncService,
    );
  });

  routes.post('/api/v1/library/<itemKey>/lrc', (
    shelf.Request request,
    String itemKey,
  ) async {
    return _handleCompositeAction(
      request,
      itemKey: itemKey,
      action: 'lrc',
      authService: authService,
      librarySyncService: librarySyncService,
    );
  });

  routes.get('/api/v1/library/<itemKey>/extras/file', (
    shelf.Request request,
    String itemKey,
  ) async {
    final auth = authService.requireAuth(request);
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      authService.database,
      authService.config,
    );
    final assetId =
        request.url.queryParameters['id'] ??
        request.url.queryParameters['asset'] ??
        '';
    if (assetId.isEmpty) {
      throw const ValidationError('Query parameter "id" is required.');
    }
    final mediaId = LibrarySyncService.parseCompositeKey(itemKey);
    final asset = await librarySyncService.fetchExtraFile(
      mediaId: mediaId,
      assetId: assetId,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    return _extraFileResponse(asset);
  });

  routes.get('/api/v1/library/<itemKey>/extras', (
    shelf.Request request,
    String itemKey,
  ) async {
    final auth = authService.requireAuth(request);
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      authService.database,
      authService.config,
    );
    final mediaId = LibrarySyncService.parseCompositeKey(itemKey);
    final items = await librarySyncService.listExtras(
      mediaId: mediaId,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    return jsonResponse(<String, Object?>{'items': items});
  });
}

Future<shelf.Response> _handleCompositeAction(
  shelf.Request request, {
  required String itemKey,
  required String action,
  required AuthService authService,
  required LibrarySyncService librarySyncService,
}) async {
  final auth = authService.requireAuth(request);
  final serverAllowAdult = PortalSerializers.readServerAllowAdult(
    authService.database,
    authService.config,
  );
  final parameters = await readJsonObject(request);
  final mediaId = LibrarySyncService.parseCompositeKey(itemKey);
  final result = await librarySyncService.runAction(
    mediaId: mediaId,
    action: action,
    parameters: parameters,
    serverAllowAdult: serverAllowAdult,
    userAllowAdult: auth.user.allowAdult,
  );
  return jsonResponse(result);
}

shelf.Response _extraFileResponse(ProxiedExtraAsset asset) {
  final disposition = asset.inline
      ? 'inline; filename="${asset.filename}"'
      : 'attachment; filename="${asset.filename}"';
  return shelf.Response.ok(
    asset.bytes,
    headers: <String, Object>{
      'content-type': asset.contentType,
      'content-disposition': disposition,
      'x-content-type-options': 'nosniff',
      'content-security-policy': sandboxAssetContentSecurityPolicy,
      'cache-control': 'private, no-store',
    },
  );
}
