import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/media_identity.dart';
import '../services/auth_service.dart';
import '../services/blocklist_service.dart';
import '../services/portal_serializers.dart';
import 'route_registry.dart';

/// Registers title blocklist listing and admin management routes.
void registerBlocklistRoutes(
  RouteRegistry routes, {
  required AuthService authService,
  required BlocklistService blocklistService,
}) {
  routes.get('/api/v1/blocklist', (shelf.Request request) {
    final auth = authService.requireAuth(authRequestContextFromShelf(request));
    final items = blocklistService.listItems(
      viewer: auth.user,
      serverAllowAdult: auth.serverAllowAdult,
      query: request.url.queryParameters['q'],
    );
    return jsonResponse(<String, Object?>{'items': items});
  });

  routes.post('/api/v1/blocklist', (shelf.Request request) async {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final body = await readJsonObject(request);
    final created = blocklistService.addItem(
      admin: auth.user,
      serverAllowAdult: auth.serverAllowAdult,
      payload: body,
    );
    return jsonResponse(created, statusCode: 201);
  });

  routes.delete('/api/v1/blocklist/<mediaType>/<providerId>/<externalId>', (
    shelf.Request request,
    String mediaTypeRaw,
    String providerIdRaw,
    String externalIdRaw,
  ) {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final mediaType = PortalSerializers.parseMediaType(
      decodePathParam(mediaTypeRaw, 'mediaType'),
    );
    final providerId = decodePathParam(
      providerIdRaw,
      'providerId',
    ).trim().toLowerCase();
    final externalId = decodePathParam(externalIdRaw, 'externalId').trim();
    if (providerId.isEmpty || externalId.isEmpty) {
      throw const ValidationError(
        'Route parameters "providerId" and "externalId" must be non-empty.',
      );
    }
    blocklistService.removeItem(
      admin: auth.user,
      serverAllowAdult: auth.serverAllowAdult,
      mediaId: CanonicalMediaId(
        mediaType: mediaType,
        providerId: providerId,
        externalId: externalId,
      ),
    );
    return noContentResponse();
  });
}
