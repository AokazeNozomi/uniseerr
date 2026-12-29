import 'dart:async';

import 'package:shelf/shelf.dart' as shelf;

import '../../errors/domain_errors.dart';
import '../../fulfillment/fulfillment_models.dart';
import '../../fulfillment/json_readers.dart';
import '../../security/shelf_security_middleware.dart';
import '../auth/auth_service.dart';
import '../http/http_json.dart';
import '../http/route_registry.dart';
import '../storage/arr_records.dart';
import 'cover_cache_service.dart';

/// Builds a sandboxed, non-cacheable raster cover image response shared by
/// catalog and library cover endpoints.
shelf.Response coverImageResponse(CachedCoverImage cover) {
  return shelf.Response.ok(
    cover.bytes,
    headers: <String, String>{
      'content-type': cover.contentType,
      'x-content-type-options': 'nosniff',
      'content-security-policy': sandboxAssetContentSecurityPolicy,
      'cache-control': 'private, no-store',
    },
  );
}

/// Registers the shared Fulfillment Protocol v1 catalog, cover proxy, release
/// search, request lifecycle, queue, and library routes used by both Inkarr
/// and Phonarr.
///
/// Static routes always precede parameterized `<externalId>` routes. Optional
/// [registerLibraryStaticRoutes] runs immediately after
/// `POST /api/v1/library/scan` and before `/api/v1/library/<externalId>*`.
void registerArrFulfillmentRoutes({
  required RouteRegistry registry,
  required CoverCacheService coverCacheService,
  required FutureOr<Object> Function({
    String? providerId,
    String? query,
    String? mode,
    String? cursor,
    required int page,
    int? limit,
  })
  browseCatalog,
  required FutureOr<Object> Function({
    required String query,
    String? providerId,
    String? cursor,
    required int page,
    int? limit,
  })
  searchCatalog,
  required FutureOr<FulfillmentCatalogDetail> Function({
    required String providerId,
    required String externalId,
  })
  getCatalogItem,
  required FutureOr<List<FulfillmentReleaseCandidate>> Function({
    required String query,
  })
  searchReleases,
  required FutureOr<FulfillmentJobStatus> Function(
    FulfillmentRequestPayload payload,
  )
  createRequest,
  required FutureOr<List<FulfillmentJobStatus>> Function(List<String> ids)
  getRequestsStatus,
  required FutureOr<FulfillmentJobStatus> Function(String remoteRequestId)
  cancelRequest,
  required FutureOr<List<JobRecord>> Function({required int limit}) listQueue,
  required FutureOr<List<FulfillmentLibraryItem>> Function({
    required int page,
    required int limit,
  })
  listLibrary,
  required FutureOr<int> Function() scanLibrary,
  required FutureOr<CachedCoverImage> Function(
    String externalId, {
    String? providerId,
  })
  getLibraryCover,
  required FutureOr<FulfillmentLibraryItem> Function(
    String externalId, {
    String? providerId,
  })
  getLibraryItem,
  required FutureOr<FulfillmentActionResult> Function({
    required String externalId,
    String? providerId,
    required String action,
    Map<String, Object?> parameters,
  })
  runLibraryAction,
  void Function(RouteRegistry registry)? registerLibraryStaticRoutes,
}) {
  // Catalog & opaque cover proxy (static routes precede <providerId>/<externalId>).
  registry.addProtected('GET', '/api/v1/catalog/browse', (
    shelf.Request request,
  ) async {
    final query = request.requestedUri.queryParameters;
    final page = await browseCatalog(
      providerId: query['providerId'],
      query: query['query'],
      mode: query['mode'] ?? query['sort'],
      cursor: query['cursor'],
      page: int.tryParse(query['page'] ?? '') ?? 1,
      limit: int.tryParse(query['limit'] ?? ''),
    );
    return jsonResponse(200, page);
  });

  registry.addProtected('GET', '/api/v1/catalog/search', (
    shelf.Request request,
  ) async {
    final query = request.requestedUri.queryParameters;
    final page = await searchCatalog(
      query: query['query'] ?? '',
      providerId: query['providerId'],
      cursor: query['cursor'],
      page: int.tryParse(query['page'] ?? '') ?? 1,
      limit: int.tryParse(query['limit'] ?? ''),
    );
    return jsonResponse(200, page);
  });

  registry.addProtected('GET', '/api/v1/catalog/cover', (
    shelf.Request request,
  ) async {
    final ref = request.requestedUri.queryParameters['ref'] ?? '';
    return coverImageResponse(await coverCacheService.fetchCover(ref));
  });

  registry.addProtected1('GET', '/api/v1/catalog/cover/<ref>', (
    shelf.Request request,
    String ref,
  ) async {
    return coverImageResponse(await coverCacheService.fetchCover(ref));
  });

  registry.addProtected2('GET', '/api/v1/catalog/<providerId>/<externalId>', (
    shelf.Request request,
    String providerId,
    String externalId,
  ) async {
    final detail = await getCatalogItem(
      providerId: decodeRouteParam(providerId, 'providerId'),
      externalId: decodeRouteParam(externalId, 'externalId'),
    );
    return jsonResponse(200, detail.toJson());
  });

  // Releases (Prowlarr).
  registry.addProtected('GET', '/api/v1/releases/search', (
    shelf.Request request,
  ) async {
    final query = request.requestedUri.queryParameters;
    final candidates = await searchReleases(query: query['query'] ?? '');
    return jsonResponse(200, <String, Object?>{
      'items': candidates
          .map((candidate) => candidate.toJson())
          .toList(growable: false),
    });
  });

  // Requests & persistent SQLite queue.
  registry.addProtected('POST', '/api/v1/requests', (
    shelf.Request request,
  ) async {
    final body = await readJsonObject(request);
    final FulfillmentRequestPayload payload;
    try {
      payload = FulfillmentRequestPayload.fromJson(body);
    } on FormatException catch (error) {
      throw ValidationError('Invalid request payload: ${error.message}');
    }
    final principal =
        request.context[registry.principalContextKey] as AuthPrincipal?;
    if (principal?.kind == AuthPrincipalKind.apiKey &&
        payload.releaseOverride != null) {
      throw const ForbiddenError(
        'API key callers may not specify releaseOverride.',
        code: 'api_key_release_override_denied',
      );
    }
    final status = await createRequest(payload);
    return jsonResponse(202, status.toJson());
  }, allowApiKey: true);

  registry.addProtected('GET', '/api/v1/requests', (
    shelf.Request request,
  ) async {
    final ids = readListQueryParameter(request, 'ids');
    final items = await getRequestsStatus(ids);
    return jsonResponse(200, <String, Object?>{
      'items': items.map((item) => item.toJson()).toList(growable: false),
    });
  }, allowApiKey: true);

  registry.addProtected('GET', '/api/v1/requests/status', (
    shelf.Request request,
  ) async {
    final ids = readListQueryParameter(request, 'ids');
    final items = await getRequestsStatus(ids);
    return jsonResponse(200, <String, Object?>{
      'items': items.map((item) => item.toJson()).toList(growable: false),
    });
  }, allowApiKey: true);

  registry.addProtected1('DELETE', '/api/v1/requests/<id>', (
    shelf.Request request,
    String id,
  ) async {
    final status = await cancelRequest(decodeRouteParam(id, 'id'));
    return jsonResponse(200, status.toJson());
  }, allowApiKey: true);

  registry.addProtected1('POST', '/api/v1/requests/<id>/cancel', (
    shelf.Request request,
    String id,
  ) async {
    final status = await cancelRequest(decodeRouteParam(id, 'id'));
    return jsonResponse(200, status.toJson());
  }, allowApiKey: true);

  registry.addProtected('GET', '/api/v1/queue', (shelf.Request request) async {
    final limit =
        int.tryParse(request.requestedUri.queryParameters['limit'] ?? '') ??
        100;
    final jobs = await listQueue(limit: limit);
    return jsonResponse(200, <String, Object?>{
      'items': jobs.map((job) => job.toJson()).toList(growable: false),
    });
  });

  // Library (static routes precede parameterized routes).
  registry.addProtected('GET', '/api/v1/library', (
    shelf.Request request,
  ) async {
    final query = request.requestedUri.queryParameters;
    final page = int.tryParse(query['page'] ?? '') ?? 1;
    final limit = int.tryParse(query['limit'] ?? '') ?? 50;
    final items = await listLibrary(page: page, limit: limit);
    return jsonResponse(200, <String, Object?>{
      'items': items.map((item) => item.toJson()).toList(growable: false),
    });
  });

  registry.addProtected('POST', '/api/v1/library/scan', (
    shelf.Request request,
  ) async {
    final scannedCount = await scanLibrary();
    return jsonResponse(200, <String, Object?>{
      'ok': true,
      'scannedWorks': scannedCount,
    });
  });

  registerLibraryStaticRoutes?.call(registry);

  registry.addProtected1('GET', '/api/v1/library/<externalId>/cover', (
    shelf.Request request,
    String externalId,
  ) async {
    final cover = await getLibraryCover(
      decodeRouteParam(externalId, 'externalId'),
      providerId: request.requestedUri.queryParameters['providerId'],
    );
    return coverImageResponse(cover);
  });

  registry.addProtected1('GET', '/api/v1/library/<externalId>', (
    shelf.Request request,
    String externalId,
  ) async {
    final item = await getLibraryItem(
      decodeRouteParam(externalId, 'externalId'),
      providerId: request.requestedUri.queryParameters['providerId'],
    );
    return jsonResponse(200, item.toJson());
  });

  registry.addProtected1('POST', '/api/v1/library/<externalId>/actions', (
    shelf.Request request,
    String externalId,
  ) async {
    final body = await readJsonObject(request);
    final FulfillmentActionRequest actionRequest;
    try {
      actionRequest = FulfillmentActionRequest.fromJson(body);
    } on FormatException catch (error) {
      throw ValidationError('Invalid action payload: ${error.message}');
    }
    final result = await runLibraryAction(
      externalId: decodeRouteParam(externalId, 'externalId'),
      providerId: request.requestedUri.queryParameters['providerId'],
      action: actionRequest.action,
      parameters: actionRequest.parameters,
    );
    return jsonResponse(200, result.toJson());
  });

  registry.addProtected2(
    'POST',
    '/api/v1/library/<externalId>/actions/<action>',
    (shelf.Request request, String externalId, String action) async {
      final body = await readJsonObject(request, allowEmpty: true);
      final parameters = body['parameters'] is Map
          ? stringKeyMap(body['parameters'] as Map)
          : body;
      final result = await runLibraryAction(
        externalId: decodeRouteParam(externalId, 'externalId'),
        providerId: request.requestedUri.queryParameters['providerId'],
        action: decodeRouteParam(action, 'action'),
        parameters: parameters,
      );
      return jsonResponse(200, result.toJson());
    },
  );
}
