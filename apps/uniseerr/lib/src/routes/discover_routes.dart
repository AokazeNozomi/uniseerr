import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/media_identity.dart';
import '../services/cover_store.dart';
import '../services/discover_service.dart';
import '../services/portal_serializers.dart';
import 'route_registry.dart';

/// Registers discovery, omnisearch, provider browse, item detail, and
/// adult-isolated opaque cover proxy routes.
void registerDiscoverRoutes(
  RouteRegistry routes, {
  required DiscoverService discoverService,
  required CoverStore coverStore,
}) {
  routes
    ..addAuth('GET', '/api/v1/discover/providers', (_, auth) async {
      final items = await discoverService.listProviders(
        serverAllowAdult: auth.serverAllowAdult,
        userAllowAdult: auth.user.allowAdult,
      );
      return jsonResponse(200, <String, Object?>{'items': items});
    })
    ..addAuth('GET', '/api/v1/discover', (request, auth) async {
      final query = request.url.queryParameters;
      final page = parseBoundedIntQueryParam(
        query,
        'page',
        defaultValue: 1,
        min: 1,
      );
      final railOffset = parseBoundedIntQueryParam(
        query,
        'railOffset',
        defaultValue: 0,
        min: 0,
      );
      final railLimit = parseBoundedIntQueryParam(
        query,
        'railLimit',
        defaultValue: DiscoverService.defaultRailLimit,
        min: 1,
      );
      final result = await discoverService.discover(
        filter: query['mediaType'] ?? 'all',
        serverAllowAdult: auth.serverAllowAdult,
        userAllowAdult: auth.user.allowAdult,
        page: page,
        railOffset: railOffset,
        railLimit: railLimit,
      );
      return jsonResponse(200, result);
    })
    ..addAuth3(
      'GET',
      '/api/v1/discover/<mediaType>/<providerId>/<externalId>',
      (_, auth, mediaType, providerId, externalId) async {
        final mediaId = CanonicalMediaId(
          mediaType: PortalSerializers.parseMediaType(
            decodeRouteParam(mediaType, 'mediaType'),
          ),
          providerId: decodeRouteParam(providerId, 'providerId'),
          externalId: decodeRouteParam(externalId, 'externalId'),
        );
        final detail = await discoverService.getItemDetail(
          mediaId: mediaId,
          serverAllowAdult: auth.serverAllowAdult,
          userAllowAdult: auth.user.allowAdult,
        );
        return jsonResponse(200, detail);
      },
    )
    ..addAuth('GET', '/api/v1/search', (request, auth) async {
      final query = request.url.queryParameters;
      final result = await discoverService.search(
        providerId: query['providerId'],
        query: query['query'] ?? '',
        mediaTypeFilter: query['mediaType'],
        serverAllowAdult: auth.serverAllowAdult,
        userAllowAdult: auth.user.allowAdult,
        page: parseBoundedIntQueryParam(query, 'page', defaultValue: 1, min: 1),
      );
      return jsonResponse(200, result);
    })
    ..addAuth('GET', '/api/v1/catalog/browse', (request, auth) async {
      final query = request.url.queryParameters;
      final limit = parseBoundedIntQueryParam(
        query,
        'limit',
        defaultValue: 24,
        min: 1,
      );
      final result = await discoverService.browseCatalog(
        mediaTypeFilter: query['mediaType'],
        providerId: query['providerId'],
        rail: query['rail'],
        query: query['query'],
        page: parseBoundedIntQueryParam(query, 'page', defaultValue: 1, min: 1),
        limit: limit.clamp(1, 100),
        serverAllowAdult: auth.serverAllowAdult,
        userAllowAdult: auth.user.allowAdult,
      );
      return jsonResponse(200, result);
    })
    ..addAuth1('GET', '/api/v1/covers/token/<token>', (_, auth, token) async {
      final cover = await coverStore.fetchByToken(
        token: token,
        serverAllowAdult: auth.serverAllowAdult,
        userAllowAdult: auth.user.allowAdult,
      );
      return _coverResponse(cover);
    })
    ..addAuth3('GET', '/api/v1/covers/<mediaType>/<providerId>/<externalId>', (
      _,
      auth,
      mediaType,
      providerId,
      externalId,
    ) async {
      final mediaId = CanonicalMediaId(
        mediaType: PortalSerializers.parseMediaType(
          decodeRouteParam(mediaType, 'mediaType'),
        ),
        providerId: decodeRouteParam(providerId, 'providerId').toLowerCase(),
        externalId: decodeRouteParam(externalId, 'externalId'),
      );
      final cover = await coverStore.fetchByCanonicalId(
        mediaId: mediaId,
        serverAllowAdult: auth.serverAllowAdult,
        userAllowAdult: auth.user.allowAdult,
      );
      return _coverResponse(cover);
    });
}

shelf.Response _coverResponse(ServedCover cover) => shelf.Response.ok(
  cover.bytes,
  headers: <String, Object>{
    'content-type': cover.contentType,
    'x-content-type-options': 'nosniff',
    'content-security-policy': sandboxAssetContentSecurityPolicy,
    'cache-control': 'private, no-store',
  },
);
