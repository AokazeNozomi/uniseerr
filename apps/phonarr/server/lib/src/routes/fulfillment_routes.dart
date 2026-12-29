import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../services/extras_service.dart';
import '../services/fulfillment_service.dart';

/// Registers Fulfillment Protocol v1 routes via [registerArrFulfillmentRoutes]
/// plus Phonarr-specific extras gallery and CBZ export routes.
void registerFulfillmentRoutes({
  required RouteRegistry registry,
  required FulfillmentService fulfillmentService,
  required CoverCacheService coverCacheService,
  required ExtrasService extrasService,
}) {
  registerArrFulfillmentRoutes(
    registry: registry,
    coverCacheService: coverCacheService,
    browseCatalog:
        ({providerId, query, mode, cursor, required page, limit}) async =>
            (await fulfillmentService.browseCatalog(
              providerId: providerId,
              query: query,
              sort: mode,
              page: page,
              limit: limit ?? 24,
            )).toJson(),
    searchCatalog:
        ({required query, providerId, cursor, required page, limit}) async =>
            (await fulfillmentService.searchCatalog(
              query: query,
              providerId: providerId,
              page: page,
              limit: limit ?? 24,
            )).toJson(),
    getCatalogItem: ({required providerId, required externalId}) =>
        fulfillmentService.getCatalogItem(
          providerId: providerId,
          externalId: externalId,
        ),
    searchReleases: ({required query}) =>
        fulfillmentService.searchReleases(query: query),
    createRequest: fulfillmentService.createRequest,
    getRequestsStatus: fulfillmentService.getRequestsStatus,
    cancelRequest: fulfillmentService.cancelRequest,
    listQueue: ({required limit}) => fulfillmentService.listQueue(limit: limit),
    listLibrary: ({required page, required limit}) =>
        fulfillmentService.listLibrary(page: page, limit: limit),
    scanLibrary: fulfillmentService.scanLibrary,
    getLibraryCover: (externalId, {providerId}) => fulfillmentService
        .getLibraryCoverBytes(externalId, providerId: providerId),
    getLibraryItem: (externalId, {providerId}) =>
        fulfillmentService.getLibraryItem(externalId, providerId: providerId),
    runLibraryAction:
        ({
          required externalId,
          providerId,
          required action,
          parameters = const {},
        }) => fulfillmentService.runLibraryAction(
          externalId: externalId,
          providerId: providerId,
          action: action,
          parameters: parameters,
        ),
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
