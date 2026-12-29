import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../services/chapter_monitor_service.dart';
import '../services/fulfillment_service.dart';
import '../services/library_service.dart';

/// Registers Fulfillment Protocol v1 routes via [registerArrFulfillmentRoutes]
/// plus Inkarr-specific session-only ongoing chapter monitoring routes.
void registerFulfillmentRoutes({
  required RouteRegistry registry,
  required FulfillmentService fulfillmentService,
  required CoverCacheService coverCacheService,
  required LibraryService libraryService,
  required ChapterMonitorService chapterMonitorService,
}) {
  registerArrFulfillmentRoutes(
    registry: registry,
    coverCacheService: coverCacheService,
    browseCatalog:
        ({providerId, query, mode, cursor, required page, limit}) async =>
            (await fulfillmentService.browseCatalog(
              providerId: providerId,
              query: query,
              mode: mode,
              cursor: cursor,
              page: page,
              limit: limit,
            )).toJson(),
    searchCatalog:
        ({required query, providerId, cursor, required page, limit}) async =>
            (await fulfillmentService.searchCatalog(
              query: query,
              providerId: providerId,
              cursor: cursor,
              page: page,
              limit: limit,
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
    listQueue: ({required limit}) =>
        fulfillmentService.listQueueJobs(limit: limit),
    listLibrary: ({required page, required limit}) =>
        fulfillmentService.listLibrary(page: page, limit: limit),
    scanLibrary: libraryService.scanLibrary,
    getLibraryCover: (externalId, {providerId}) =>
        fulfillmentService.getLibraryCover(externalId, providerId: providerId),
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
    registerLibraryStaticRoutes: (registry) {
      // Static /api/v1/library/check-updates must precede parameterized routes.
      registry.addProtected('POST', '/api/v1/library/check-updates', (
        shelf.Request request,
      ) async {
        final body = await readJsonObject(request, allowEmpty: true);
        final rawMax = body['maxWorksPerRun'];
        int? maxWorksPerRun;
        if (rawMax != null) {
          if (rawMax is! int || rawMax < 1 || rawMax > 100) {
            throw const ValidationError(
              'Field "maxWorksPerRun" must be an integer between 1 and 100.',
            );
          }
          maxWorksPerRun = rawMax;
        }
        final summary = await chapterMonitorService.checkDueWorks(
          maxWorksPerRun: maxWorksPerRun,
        );
        return jsonResponse(200, summary.toJson());
      });

      registry.addProtected1(
        'PATCH',
        '/api/v1/library/<externalId>/monitoring',
        (shelf.Request request, String externalId) async {
          final body = await readJsonObject(request);
          final monitored = body['monitored'];
          if (monitored is! bool) {
            throw const ValidationError('Field "monitored" must be a boolean.');
          }
          final resolvedProvider = _resolveConsistentProviderId(request, body);
          final updated = chapterMonitorService.setWorkMonitoring(
            externalId: decodeRouteParam(externalId, 'externalId'),
            providerId: resolvedProvider,
            monitored: monitored,
          );
          return jsonResponse(200, updated.toFulfillmentLibraryItem().toJson());
        },
      );

      registry.addProtected1(
        'POST',
        '/api/v1/library/<externalId>/check-updates',
        (shelf.Request request, String externalId) async {
          final body = await readJsonObject(request, allowEmpty: true);
          final resolvedProvider = _resolveConsistentProviderId(request, body);
          final result = await chapterMonitorService.checkSingleWork(
            externalId: decodeRouteParam(externalId, 'externalId'),
            providerId: resolvedProvider,
          );
          return jsonResponse(200, result.toJson());
        },
      );
    },
  );
}

String? _resolveConsistentProviderId(
  shelf.Request request,
  Map<String, Object?> body,
) {
  final queryProvider = request.requestedUri.queryParameters['providerId']
      ?.trim();
  final bodyProvider = body['providerId'] is String
      ? (body['providerId'] as String).trim()
      : null;
  if (queryProvider != null &&
      queryProvider.isNotEmpty &&
      bodyProvider != null &&
      bodyProvider.isNotEmpty &&
      queryProvider != bodyProvider) {
    throw const ValidationError(
      'Conflicting providerId values in query and body.',
    );
  }
  if (queryProvider != null && queryProvider.isNotEmpty) {
    return queryProvider;
  }
  if (bodyProvider != null && bodyProvider.isNotEmpty) {
    return bodyProvider;
  }
  return null;
}
