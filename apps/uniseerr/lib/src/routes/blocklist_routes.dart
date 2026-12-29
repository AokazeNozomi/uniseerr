import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/media_identity.dart';
import '../services/blocklist_service.dart';
import '../services/portal_serializers.dart';
import 'route_registry.dart';

/// Registers title blocklist listing and admin management routes.
void registerBlocklistRoutes(
  RouteRegistry routes, {
  required BlocklistService blocklistService,
}) {
  routes
    ..addAuth('GET', '/api/v1/blocklist', (request, auth) {
      final query = request.url.queryParameters;
      final limit = parseBoundedIntQueryParam(
        query,
        'limit',
        defaultValue: BlocklistService.defaultBlocklistPageLimit,
        min: 1,
        max: BlocklistService.maxBlocklistPageLimit,
      );
      final offset = parseBoundedIntQueryParam(
        query,
        'offset',
        defaultValue: 0,
        min: 0,
      );
      final page = blocklistService.listItems(
        viewer: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        query: query['q'],
        limit: limit,
        offset: offset,
      );
      return jsonResponse(200, page);
    })
    ..addAdmin('POST', '/api/v1/blocklist', (request, auth) async {
      final body = await readJsonObject(request);
      final created = blocklistService.addItem(
        admin: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        payload: body,
      );
      return jsonResponse(201, created);
    })
    ..addAdmin3(
      'DELETE',
      '/api/v1/blocklist/<mediaType>/<providerId>/<externalId>',
      (_, auth, mediaTypeRaw, providerIdRaw, externalIdRaw) {
        final mediaType = PortalSerializers.parseMediaType(
          decodeRouteParam(mediaTypeRaw, 'mediaType'),
        );
        final providerId = decodeRouteParam(
          providerIdRaw,
          'providerId',
        ).toLowerCase();
        final externalId = decodeRouteParam(externalIdRaw, 'externalId');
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
      },
    );
}
