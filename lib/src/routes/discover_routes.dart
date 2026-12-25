import 'package:shelf/shelf.dart' as shelf;

import '../domain/media_identity.dart';
import '../services/auth_service.dart';
import '../services/cover_store.dart';
import '../services/discover_service.dart';
import '../services/portal_serializers.dart';
import 'route_registry.dart';

/// Strict sandbox CSP applied to proxied cover image bytes.
const String sandboxAssetContentSecurityPolicy = "default-src 'none'; sandbox";

/// Registers discovery, omnisearch, provider browse, item detail, release
/// search, and adult-isolated opaque cover proxy routes.
void registerDiscoverRoutes(
  RouteRegistry routes, {
  required AuthService authService,
  required DiscoverService discoverService,
  required CoverStore coverStore,
}) {
  routes.get('/api/v1/discover', (shelf.Request request) async {
    final auth = authService.requireAuth(request);
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      authService.database,
      authService.config,
    );
    final query = request.url.queryParameters;
    final page = _parsePage(query['page']);
    final result = await discoverService.discover(
      filter: query['mediaType'] ?? 'all',
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
      page: page,
    );
    return jsonResponse(result);
  });

  routes.get(
    '/api/v1/discover/<mediaType>/<providerId>/<externalId>/releases',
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
      final parsedType = PortalSerializers.parseMediaType(
        decodePathParam(mediaType, 'mediaType'),
      );
      final cleanProvider = decodePathParam(providerId, 'providerId');
      final cleanExternal = decodePathParam(externalId, 'externalId');
      final queryText = request.url.queryParameters['query'] ?? cleanExternal;
      final releases = await discoverService.searchReleases(
        query: queryText,
        mediaType: parsedType,
        providerId: cleanProvider,
        externalId: cleanExternal,
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: auth.user.allowAdult,
      );
      return jsonResponse(<String, Object?>{'releases': releases});
    },
  );

  routes.get('/api/v1/discover/<mediaType>/<providerId>/<externalId>', (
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
    final detail = await discoverService.getItemDetail(
      mediaId: mediaId,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    return jsonResponse(detail);
  });

  routes.get('/api/v1/search', (shelf.Request request) async {
    final auth = authService.requireAuth(request);
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      authService.database,
      authService.config,
    );
    final query = request.url.queryParameters;
    final result = await discoverService.search(
      providerId: query['providerId'],
      query: query['query'] ?? '',
      mediaTypeFilter: query['mediaType'],
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
      page: _parsePage(query['page']),
    );
    return jsonResponse(result);
  });

  routes.get('/api/v1/catalog/browse', (shelf.Request request) async {
    final auth = authService.requireAuth(request);
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      authService.database,
      authService.config,
    );
    final query = request.url.queryParameters;
    final limit = int.tryParse(query['limit'] ?? '24') ?? 24;
    final result = await discoverService.browseCatalog(
      mediaTypeFilter: query['mediaType'],
      providerId: query['providerId'],
      query: query['query'],
      page: _parsePage(query['page']),
      limit: limit.clamp(1, 100),
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    return jsonResponse(result);
  });

  routes.get('/api/v1/catalog/<mediaType>/<providerId>/<externalId>', (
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
    final detail = await discoverService.getItemDetail(
      mediaId: mediaId,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    return jsonResponse(detail);
  });

  routes.get('/api/v1/releases/search', (shelf.Request request) async {
    final auth = authService.requireAuth(request);
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      authService.database,
      authService.config,
    );
    final query = request.url.queryParameters;
    final rawMediaType = query['mediaType']?.trim();
    final mediaType = rawMediaType != null && rawMediaType.isNotEmpty
        ? PortalSerializers.parseMediaType(rawMediaType)
        : null;
    final releases = await discoverService.searchReleases(
      query: query['query'] ?? '',
      mediaType: mediaType,
      providerId: query['providerId'],
      externalId: query['externalId'],
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    return jsonResponse(<String, Object?>{
      'releases': releases,
      'items': releases,
    });
  });

  routes.get('/api/v1/covers/token/<token>', (
    shelf.Request request,
    String token,
  ) async {
    final auth = authService.requireAuth(request);
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      authService.database,
      authService.config,
    );
    final cover = await coverStore.fetchByToken(
      token: token,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    return shelf.Response.ok(
      cover.bytes,
      headers: <String, Object>{
        'content-type': cover.contentType,
        'x-content-type-options': 'nosniff',
        'content-security-policy': sandboxAssetContentSecurityPolicy,
        'cache-control': 'private, no-store',
      },
    );
  });

  routes.get('/api/v1/covers/<mediaType>/<providerId>/<externalId>', (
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
    final cover = await coverStore.fetchByCanonicalId(
      mediaId: mediaId,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    return shelf.Response.ok(
      cover.bytes,
      headers: <String, Object>{
        'content-type': cover.contentType,
        'x-content-type-options': 'nosniff',
        'content-security-policy': sandboxAssetContentSecurityPolicy,
        'cache-control': 'private, no-store',
      },
    );
  });
}

int _parsePage(String? rawPage) {
  final parsed = int.tryParse(rawPage ?? '1') ?? 1;
  return parsed < 1 ? 1 : parsed;
}
