import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/inkarr_models.dart';
import '../services/chapter_monitor_service.dart';
import '../services/fulfillment_service.dart';
import '../services/library_service.dart';

/// Registers Fulfillment Protocol v1 catalog, release, request, queue, library,
/// and hydration routes.
void registerFulfillmentRoutes({
  required RouteRegistry registry,
  required FulfillmentService fulfillmentService,
  required CoverCacheService coverCacheService,
  required LibraryService libraryService,
  required ChapterMonitorService chapterMonitorService,
}) {
  // Catalog & opaque cover proxy (static routes precede <providerId>/<externalId>)
  registry.addProtected('GET', '/api/v1/catalog/browse', (
    shelf.Request request,
  ) async {
    final query = request.requestedUri.queryParameters;
    final page = await fulfillmentService.browseCatalog(
      providerId: query['providerId'],
      query: query['query'],
      mode: query['mode'] ?? query['sort'],
      cursor: query['cursor'],
      page: int.tryParse(query['page'] ?? '') ?? 1,
      limit: int.tryParse(query['limit'] ?? ''),
    );
    return jsonResponse(200, <String, Object?>{
      'items': page.items.map((item) => item.toJson()).toList(growable: false),
      'hasMore': page.hasMore,
    });
  });

  registry.addProtected('GET', '/api/v1/catalog/search', (
    shelf.Request request,
  ) async {
    final query = request.requestedUri.queryParameters;
    final page = await fulfillmentService.searchCatalog(
      query: query['query'] ?? '',
      providerId: query['providerId'],
      cursor: query['cursor'],
      page: int.tryParse(query['page'] ?? '') ?? 1,
      limit: int.tryParse(query['limit'] ?? ''),
    );
    return jsonResponse(200, <String, Object?>{
      'items': page.items.map((item) => item.toJson()).toList(growable: false),
      'hasMore': page.hasMore,
    });
  });

  registry.addProtected('GET', '/api/v1/catalog/cover', (
    shelf.Request request,
  ) async {
    final ref = request.requestedUri.queryParameters['ref'] ?? '';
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
  });

  registry.addProtected1('GET', '/api/v1/catalog/cover/<ref>', (
    shelf.Request request,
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
  });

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

  // Releases (Prowlarr Books/Comics categories: 7000, 7030)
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

  // Requests & persistent SQLite queue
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
    final jobs = fulfillmentService.listQueueJobs(limit: limit);
    return jsonResponse(200, <String, Object?>{
      'items': jobs.map((job) => job.toJson()).toList(growable: false),
    });
  });

  // Library & hydration actions (static routes precede parameterized routes)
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
    final scannedCount = await libraryService.scanLibrary();
    return jsonResponse(200, <String, Object?>{
      'ok': true,
      'scannedWorks': scannedCount,
    });
  });

  // Session-only chapter monitoring routes (never allow X-Api-Key).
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

  registry.addProtected1('PATCH', '/api/v1/library/<externalId>/monitoring', (
    shelf.Request request,
    String externalId,
  ) async {
    final body = await readJsonObject(request);
    final monitored = body['monitored'];
    if (monitored is! bool) {
      throw const ValidationError('Field "monitored" must be a boolean.');
    }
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
    final resolvedProvider = (queryProvider != null && queryProvider.isNotEmpty)
        ? queryProvider
        : (bodyProvider != null && bodyProvider.isNotEmpty
              ? bodyProvider
              : null);
    final updated = chapterMonitorService.setWorkMonitoring(
      externalId: decodeRouteParam(externalId, 'externalId'),
      providerId: resolvedProvider,
      monitored: monitored,
    );
    return jsonResponse(200, updated.toFulfillmentLibraryItem().toJson());
  });

  registry.addProtected1('POST', '/api/v1/library/<externalId>/check-updates', (
    shelf.Request request,
    String externalId,
  ) async {
    final body = await readJsonObject(request, allowEmpty: true);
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
    final resolvedProvider = (queryProvider != null && queryProvider.isNotEmpty)
        ? queryProvider
        : (bodyProvider != null && bodyProvider.isNotEmpty
              ? bodyProvider
              : null);
    final result = await chapterMonitorService.checkSingleWork(
      externalId: decodeRouteParam(externalId, 'externalId'),
      providerId: resolvedProvider,
    );
    return jsonResponse(200, result.toJson());
  });

  registry.addProtected1('GET', '/api/v1/library/<externalId>/cover', (
    shelf.Request request,
    String externalId,
  ) async {
    final cover = await fulfillmentService.getLibraryCover(
      decodeRouteParam(externalId, 'externalId'),
      providerId: request.requestedUri.queryParameters['providerId'],
    );
    return shelf.Response.ok(
      cover.bytes,
      headers: <String, String>{
        'content-type': cover.contentType,
        'x-content-type-options': 'nosniff',
        'content-security-policy': sandboxAssetContentSecurityPolicy,
        'cache-control': 'private, max-age=3600',
      },
    );
  });

  registry.addProtected1('GET', '/api/v1/library/<externalId>', (
    shelf.Request request,
    String externalId,
  ) {
    final item = fulfillmentService.getLibraryItem(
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
          ? stringKeyMap(body['parameters'] as Map)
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
}
