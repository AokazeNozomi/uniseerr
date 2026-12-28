import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/media_identity.dart';
import '../services/auth_service.dart';
import '../services/cover_store.dart';
import '../services/discover_service.dart';
import '../services/portal_serializers.dart';
import 'route_registry.dart';

/// Registers discovery, omnisearch, provider browse, item detail, release
/// search, and adult-isolated opaque cover proxy routes.
void registerDiscoverRoutes(
  RouteRegistry routes, {
  required AuthService authService,
  required DiscoverService discoverService,
  required CoverStore coverStore,
}) {
  routes.get('/api/v1/discover/providers', (shelf.Request request) async {
    final auth = authService.requireAuth(authRequestContextFromShelf(request));
    final items = await discoverService.listProviders(
      serverAllowAdult: auth.serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    return jsonResponse(<String, Object?>{'items': items});
  });

  routes.get('/api/v1/discover', (shelf.Request request) async {
    final auth = authService.requireAuth(authRequestContextFromShelf(request));
    final query = request.url.queryParameters;
    final page = _parsePage(query['page']);
    final railOffset = _parseNonNegativeQueryInt(
      query['railOffset'],
      name: 'railOffset',
      fallback: 0,
    );
    final railLimit = _parsePositiveQueryInt(
      query['railLimit'],
      name: 'railLimit',
      fallback: DiscoverService.defaultRailLimit,
    );
    final result = await discoverService.discover(
      filter: query['mediaType'] ?? 'all',
      serverAllowAdult: auth.serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
      page: page,
      railOffset: railOffset,
      railLimit: railLimit,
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
      final auth = authService.requireAuth(
        authRequestContextFromShelf(request),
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
        serverAllowAdult: auth.serverAllowAdult,
        userAllowAdult: auth.user.allowAdult,
      );
      return jsonResponse(<String, Object?>{'releases': releases});
    },
  );

  routes.get(
    '/api/v1/discover/<mediaType>/<providerId>/<externalId>',
    (
      shelf.Request request,
      String mediaType,
      String providerId,
      String externalId,
    ) => _handleItemDetail(
      request,
      mediaType: mediaType,
      providerId: providerId,
      externalId: externalId,
      authService: authService,
      discoverService: discoverService,
    ),
  );

  routes.get('/api/v1/search', (shelf.Request request) async {
    final auth = authService.requireAuth(authRequestContextFromShelf(request));
    final query = request.url.queryParameters;
    final result = await discoverService.search(
      providerId: query['providerId'],
      query: query['query'] ?? '',
      mediaTypeFilter: query['mediaType'],
      serverAllowAdult: auth.serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
      page: _parsePage(query['page']),
    );
    return jsonResponse(result);
  });

  routes.get('/api/v1/catalog/browse', (shelf.Request request) async {
    final auth = authService.requireAuth(authRequestContextFromShelf(request));
    final query = request.url.queryParameters;
    final limit = _parsePositiveQueryInt(
      query['limit'],
      name: 'limit',
      fallback: 24,
    );
    final result = await discoverService.browseCatalog(
      mediaTypeFilter: query['mediaType'],
      providerId: query['providerId'],
      rail: query['rail'],
      query: query['query'],
      page: _parsePage(query['page']),
      limit: limit.clamp(1, 100),
      serverAllowAdult: auth.serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    return jsonResponse(result);
  });

  routes.get(
    '/api/v1/catalog/<mediaType>/<providerId>/<externalId>',
    (
      shelf.Request request,
      String mediaType,
      String providerId,
      String externalId,
    ) => _handleItemDetail(
      request,
      mediaType: mediaType,
      providerId: providerId,
      externalId: externalId,
      authService: authService,
      discoverService: discoverService,
    ),
  );

  routes.get('/api/v1/releases/search', (shelf.Request request) async {
    final auth = authService.requireAuth(authRequestContextFromShelf(request));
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
      serverAllowAdult: auth.serverAllowAdult,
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
    final auth = authService.requireAuth(authRequestContextFromShelf(request));
    final cover = await coverStore.fetchByToken(
      token: token,
      serverAllowAdult: auth.serverAllowAdult,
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
    final auth = authService.requireAuth(authRequestContextFromShelf(request));
    final mediaId = CanonicalMediaId(
      mediaType: PortalSerializers.parseMediaType(
        decodePathParam(mediaType, 'mediaType'),
      ),
      providerId: decodePathParam(providerId, 'providerId').toLowerCase(),
      externalId: decodePathParam(externalId, 'externalId'),
    );
    final cover = await coverStore.fetchByCanonicalId(
      mediaId: mediaId,
      serverAllowAdult: auth.serverAllowAdult,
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

Future<shelf.Response> _handleItemDetail(
  shelf.Request request, {
  required String mediaType,
  required String providerId,
  required String externalId,
  required AuthService authService,
  required DiscoverService discoverService,
}) async {
  final auth = authService.requireAuth(authRequestContextFromShelf(request));
  final mediaId = CanonicalMediaId(
    mediaType: PortalSerializers.parseMediaType(
      decodePathParam(mediaType, 'mediaType'),
    ),
    providerId: decodePathParam(providerId, 'providerId'),
    externalId: decodePathParam(externalId, 'externalId'),
  );
  final detail = await discoverService.getItemDetail(
    mediaId: mediaId,
    serverAllowAdult: auth.serverAllowAdult,
    userAllowAdult: auth.user.allowAdult,
  );
  return jsonResponse(detail);
}

int _parsePage(String? rawPage) =>
    _parsePositiveQueryInt(rawPage, name: 'page', fallback: 1);

int _parsePositiveQueryInt(
  String? rawValue, {
  required String name,
  required int fallback,
}) {
  if (rawValue == null || rawValue.trim().isEmpty) {
    return fallback;
  }
  final parsed = int.tryParse(rawValue.trim());
  if (parsed == null || parsed < 1) {
    throw ValidationError(
      'Query parameter "$name" must be a positive integer.',
    );
  }
  return parsed;
}

int _parseNonNegativeQueryInt(
  String? rawValue, {
  required String name,
  required int fallback,
}) {
  if (rawValue == null || rawValue.trim().isEmpty) {
    return fallback;
  }
  final parsed = int.tryParse(rawValue.trim());
  if (parsed == null || parsed < 0) {
    throw ValidationError(
      'Query parameter "$name" must be a non-negative integer.',
    );
  }
  return parsed;
}
