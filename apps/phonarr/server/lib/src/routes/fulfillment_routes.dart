import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../services/extras_service.dart';
import '../services/fulfillment_service.dart';

/// Registers Fulfillment Protocol v1 catalog, release, request, queue, library,
/// and extras routes.
void registerFulfillmentRoutes({
  required RouteRegistry registry,
  required FulfillmentService fulfillmentService,
  required CoverCacheService coverCacheService,
  required ExtrasService extrasService,
}) {
  // Catalog & Cover (static segments must precede <providerId>/<externalId>)
  registry.addProtected('GET', '/api/v1/catalog/browse', (
    shelf.Request request,
  ) async {
    final query = request.requestedUri.queryParameters;
    final page = await fulfillmentService.browseCatalog(
      providerId: query['providerId'],
      query: query['query'],
      sort: query['sort'],
      page: int.tryParse(query['page'] ?? '') ?? 1,
      limit: int.tryParse(query['limit'] ?? '') ?? 24,
    );
    return jsonResponse(200, page.toJson());
  });

  registry.addProtected('GET', '/api/v1/catalog/search', (
    shelf.Request request,
  ) async {
    final query = request.requestedUri.queryParameters;
    final page = await fulfillmentService.searchCatalog(
      query: query['query'] ?? '',
      providerId: query['providerId'],
      page: int.tryParse(query['page'] ?? '') ?? 1,
      limit: int.tryParse(query['limit'] ?? '') ?? 24,
    );
    return jsonResponse(200, page.toJson());
  });

  registry.addProtected(
    'GET',
    '/api/v1/catalog/cover',
    (shelf.Request request) => _serveCover(
      coverCacheService,
      request.requestedUri.queryParameters['ref'] ?? '',
    ),
  );

  registry.addProtected1(
    'GET',
    '/api/v1/catalog/cover/<ref>',
    (shelf.Request request, String ref) => _serveCover(coverCacheService, ref),
  );

  registry.addProtected2('GET', '/api/v1/catalog/<providerId>/<externalId>', (
    shelf.Request request,
    String providerId,
    String externalId,
  ) async {
    final detail = await fulfillmentService.getCatalogItem(
      providerId: decodeRouteParam(providerId, 'providerId'),
      externalId: decodeRouteParam(externalId, 'externalId'),
    );
    return jsonResponse(200, detail.toJson());
  });

  // Releases (Prowlarr audio categories)
  registry.addProtected('GET', '/api/v1/releases/search', (
    shelf.Request request,
  ) async {
    final query = request.requestedUri.queryParameters;
    final candidates = await fulfillmentService.searchReleases(
      query: query['query'] ?? '',
    );
    return jsonResponse(200, <String, Object?>{
      'items': candidates
          .map((candidate) => candidate.toJson())
          .toList(growable: false),
    });
  });

  // Requests & Queue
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
    final status = await fulfillmentService.createRequest(payload);
    return jsonResponse(202, status.toJson());
  }, allowApiKey: true);

  registry.addProtected('GET', '/api/v1/requests', (shelf.Request request) {
    final ids = readListQueryParameter(request, 'ids');
    final items = fulfillmentService.getRequestsStatus(ids);
    return jsonResponse(200, <String, Object?>{
      'items': items.map((item) => item.toJson()).toList(growable: false),
    });
  }, allowApiKey: true);

  registry.addProtected('GET', '/api/v1/requests/status', (
    shelf.Request request,
  ) {
    final ids = readListQueryParameter(request, 'ids');
    final items = fulfillmentService.getRequestsStatus(ids);
    return jsonResponse(200, <String, Object?>{
      'items': items.map((item) => item.toJson()).toList(growable: false),
    });
  }, allowApiKey: true);

  registry.addProtected1('DELETE', '/api/v1/requests/<id>', (
    shelf.Request request,
    String id,
  ) async {
    final status = await fulfillmentService.cancelRequest(
      decodeRouteParam(id, 'id'),
    );
    return jsonResponse(200, status.toJson());
  }, allowApiKey: true);

  registry.addProtected1('POST', '/api/v1/requests/<id>/cancel', (
    shelf.Request request,
    String id,
  ) async {
    final status = await fulfillmentService.cancelRequest(
      decodeRouteParam(id, 'id'),
    );
    return jsonResponse(200, status.toJson());
  }, allowApiKey: true);

  registry.addProtected('GET', '/api/v1/queue', (shelf.Request request) {
    final limit =
        int.tryParse(request.requestedUri.queryParameters['limit'] ?? '') ??
        100;
    final jobs = fulfillmentService.listQueue(limit: limit);
    return jsonResponse(200, <String, Object?>{
      'items': jobs.map((job) => job.toJson()).toList(growable: false),
    });
  });

  // Library & Extras (static routes registered before parameterized ones)
  registry.addProtected('GET', '/api/v1/library', (shelf.Request request) {
    final query = request.requestedUri.queryParameters;
    final page = int.tryParse(query['page'] ?? '') ?? 1;
    final limit = int.tryParse(query['limit'] ?? '') ?? 50;
    final items = fulfillmentService.listLibrary(page: page, limit: limit);
    return jsonResponse(200, <String, Object?>{
      'items': items.map((item) => item.toJson()).toList(growable: false),
    });
  });

  registry.addProtected('POST', '/api/v1/library/scan', (
    shelf.Request request,
  ) async {
    final scannedCount = await fulfillmentService.scanLibrary();
    return jsonResponse(200, <String, Object?>{
      'ok': true,
      'scannedWorks': scannedCount,
    });
  });

  registry.addProtected1('GET', '/api/v1/library/<externalId>/cover', (
    shelf.Request request,
    String externalId,
  ) async {
    final cover = await fulfillmentService.getLibraryCoverBytes(
      decodeRouteParam(externalId, 'externalId'),
      providerId: request.requestedUri.queryParameters['providerId'],
    );
    return shelf.Response.ok(
      cover.bytes,
      headers: <String, String>{
        'content-type': cover.contentType,
        'x-content-type-options': 'nosniff',
        'content-security-policy': sandboxAssetContentSecurityPolicy,
        'cache-control': 'private, no-store',
      },
    );
  });

  registry.addProtected1('GET', '/api/v1/library/<externalId>', (
    shelf.Request request,
    String externalId,
  ) async {
    final item = await fulfillmentService.getLibraryItem(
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
    final result = await fulfillmentService.runLibraryAction(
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
          ? <String, Object?>{
              for (final entry in (body['parameters'] as Map).entries)
                if (entry.key is String) entry.key as String: entry.value,
            }
          : body;
      final result = await fulfillmentService.runLibraryAction(
        externalId: decodeRouteParam(externalId, 'externalId'),
        providerId: request.requestedUri.queryParameters['providerId'],
        action: decodeRouteParam(action, 'action'),
        parameters: parameters,
      );
      return jsonResponse(200, result.toJson());
    },
  );

  registry.addProtected1('GET', '/api/v1/library/<externalId>/extras', (
    shelf.Request request,
    String externalId,
  ) async {
    final entries = await extrasService.listExtras(
      decodeRouteParam(externalId, 'externalId'),
      providerId: request.requestedUri.queryParameters['providerId'],
    );
    return jsonResponse(200, <String, Object?>{
      'items': entries.map((entry) => entry.toJson()).toList(growable: false),
    });
  });

  registry.addProtected1(
    'GET',
    '/api/v1/library/<externalId>/extras/export.cbz',
    (shelf.Request request, String externalId) async {
      final decodedId = decodeRouteParam(externalId, 'externalId');
      final bytes = await extrasService.buildExtrasCbzBytes(
        decodedId,
        providerId: request.requestedUri.queryParameters['providerId'],
      );
      final safeName = sanitizeFilename('$decodedId-extras.cbz');
      return shelf.Response.ok(
        bytes,
        headers: <String, String>{
          'content-type': 'application/vnd.comicbook+zip',
          'content-disposition': 'attachment; filename="$safeName"',
          'x-content-type-options': 'nosniff',
          'content-security-policy': sandboxAssetContentSecurityPolicy,
          'cache-control': 'no-store',
        },
      );
    },
  );

  registry.addProtected2(
    'GET',
    '/api/v1/library/<externalId>/extras/<filePath|.*>',
    (shelf.Request request, String externalId, String filePath) async {
      final served = await extrasService.readExtraFile(
        decodeRouteParam(externalId, 'externalId'),
        decodeRouteParam(filePath, 'filePath'),
        providerId: request.requestedUri.queryParameters['providerId'],
      );
      return shelf.Response.ok(served.bytes, headers: served.toHeaders());
    },
  );
}

Future<shelf.Response> _serveCover(
  CoverCacheService coverCacheService,
  String ref,
) async {
  final cover = await coverCacheService.fetchCover(ref);
  return shelf.Response.ok(
    cover.bytes,
    headers: <String, String>{
      'content-type': cover.contentType,
      'x-content-type-options': 'nosniff',
      'content-security-policy': sandboxAssetContentSecurityPolicy,
      'cache-control': 'private, max-age=3600',
    },
  );
}
