import 'package:uniseerr_core/uniseerr_core.dart';

import '../services/library_sync_service.dart';
import '../services/portal_serializers.dart';
import 'route_registry.dart';

/// Registers read-only Media Server library availability and admin sync routes.
void registerLibraryRoutes(
  RouteRegistry routes, {
  required LibrarySyncService librarySyncService,
}) {
  routes
    ..addAuth('GET', '/api/v1/library', (request, auth) {
      final query = request.url.queryParameters;
      final rawMediaType = query['mediaType']?.trim();
      final mediaType = rawMediaType != null && rawMediaType.isNotEmpty
          ? PortalSerializers.parseMediaType(rawMediaType)
          : null;
      final limit = parseBoundedIntQueryParam(
        query,
        'limit',
        defaultValue: LibrarySyncService.defaultLibraryPageLimit,
        min: 1,
        max: LibrarySyncService.maxLibraryPageLimit,
      );
      final offset = parseBoundedIntQueryParam(
        query,
        'offset',
        defaultValue: 0,
        min: 0,
      );
      final page = librarySyncService.listLibrary(
        serverAllowAdult: auth.serverAllowAdult,
        userAllowAdult: auth.user.allowAdult,
        mediaType: mediaType,
        instanceId: query['instanceId'],
        query: query['q'],
        sort: query['sort'] ?? 'recent',
        limit: limit,
        offset: offset,
      );
      return jsonResponse(200, page);
    })
    ..addAdmin('POST', '/api/v1/library/sync', (_, _) async {
      final summary = await librarySyncService.syncAll();
      return jsonResponse(200, summary);
    });
}
