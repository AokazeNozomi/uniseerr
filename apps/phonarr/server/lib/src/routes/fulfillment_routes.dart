import 'dart:convert';

import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../pipeline/asmr_importer.dart';
import '../pipeline/extras_service.dart';
import '../services/cover_cache_service.dart';
import '../services/fulfillment_service.dart';
import '../storage/phonarr_database.dart';

/// Registers Fulfillment Protocol v1 catalog, release, request, queue, library,
/// extras, and per-user provider session routes.
void registerFulfillmentRoutes({
  required RouteRegistry registry,
  required PhonarrDatabase database,
  required FulfillmentService fulfillmentService,
  required CoverCacheService coverCacheService,
  required ExtrasService extrasService,
  required ProviderSession providerSession,
  required AsmrImporter asmrImporter,
}) {
  // Catalog & Cover (static segments must precede <providerId>/<externalId>)
  registry.addProtected('GET', '/api/v1/catalog/browse', (
    shelf.Request request,
  ) async {
    final query = request.requestedUri.queryParameters;
    final items = await fulfillmentService.browseCatalog(
      providerId: query['providerId'],
      query: query['query'],
      sort: query['sort'],
      page: int.tryParse(query['page'] ?? '') ?? 1,
      limit: int.tryParse(query['limit'] ?? '') ?? 24,
    );
    return jsonResponse(200, <String, Object?>{
      'items': items.map((item) => item.toJson()).toList(growable: false),
    });
  });

  registry.addProtected('GET', '/api/v1/catalog/search', (
    shelf.Request request,
  ) async {
    final query = request.requestedUri.queryParameters;
    final items = await fulfillmentService.searchCatalog(
      query: query['query'] ?? '',
      providerId: query['providerId'],
      page: int.tryParse(query['page'] ?? '') ?? 1,
      limit: int.tryParse(query['limit'] ?? '') ?? 24,
    );
    return jsonResponse(200, <String, Object?>{
      'items': items.map((item) => item.toJson()).toList(growable: false),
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
        'content-security-policy': "default-src 'none'; sandbox",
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
        'content-security-policy': "default-src 'none'; sandbox",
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
      providerId: _decodeParam(providerId, 'providerId'),
      externalId: _decodeParam(externalId, 'externalId'),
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
      providerId: query['providerId'],
      externalId: query['externalId'],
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
    final status = await fulfillmentService.createRequest(payload);
    return jsonResponse(202, status.toJson());
  });

  registry.addProtected('GET', '/api/v1/requests', (shelf.Request request) {
    final ids = readListQueryParameter(request, 'ids');
    final items = fulfillmentService.getRequestsStatus(ids);
    return jsonResponse(200, <String, Object?>{
      'items': items.map((item) => item.toJson()).toList(growable: false),
    });
  });

  registry.addProtected('GET', '/api/v1/requests/status', (
    shelf.Request request,
  ) {
    final ids = readListQueryParameter(request, 'ids');
    final items = fulfillmentService.getRequestsStatus(ids);
    return jsonResponse(200, <String, Object?>{
      'items': items.map((item) => item.toJson()).toList(growable: false),
    });
  });

  registry.addProtected1('DELETE', '/api/v1/requests/<id>', (
    shelf.Request request,
    String id,
  ) async {
    final status = await fulfillmentService.cancelRequest(
      _decodeParam(id, 'id'),
    );
    return jsonResponse(200, status.toJson());
  });

  registry.addProtected1('POST', '/api/v1/requests/<id>/cancel', (
    shelf.Request request,
    String id,
  ) async {
    final status = await fulfillmentService.cancelRequest(
      _decodeParam(id, 'id'),
    );
    return jsonResponse(200, status.toJson());
  });

  registry.addProtected('GET', '/api/v1/queue', (shelf.Request request) {
    final limit =
        int.tryParse(request.requestedUri.queryParameters['limit'] ?? '') ??
        100;
    final jobs = database.jobs.listRecent(limit: limit.clamp(1, 500));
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
    final scannedCount = await asmrImporter.scanLibrary();
    return jsonResponse(200, <String, Object?>{
      'ok': true,
      'scannedWorks': scannedCount,
    });
  });

  registry.addProtected1('GET', '/api/v1/library/<externalId>', (
    shelf.Request request,
    String externalId,
  ) async {
    final item = await fulfillmentService.getLibraryItem(
      _decodeParam(externalId, 'externalId'),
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
      externalId: _decodeParam(externalId, 'externalId'),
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
        externalId: _decodeParam(externalId, 'externalId'),
        action: _decodeParam(action, 'action'),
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
      _decodeParam(externalId, 'externalId'),
    );
    return jsonResponse(200, <String, Object?>{
      'items': entries.map((entry) => entry.toJson()).toList(growable: false),
    });
  });

  registry.addProtected1(
    'GET',
    '/api/v1/library/<externalId>/extras/export.cbz',
    (shelf.Request request, String externalId) async {
      final decodedId = _decodeParam(externalId, 'externalId');
      final bytes = await extrasService.buildExtrasCbzBytes(decodedId);
      final safeName = sanitizeFilename('$decodedId-extras.cbz');
      return shelf.Response.ok(
        bytes,
        headers: <String, String>{
          'content-type': 'application/vnd.comicbook+zip',
          'content-disposition': 'attachment; filename="$safeName"',
          'x-content-type-options': 'nosniff',
          'content-security-policy': "default-src 'none'; sandbox",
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
        _decodeParam(externalId, 'externalId'),
        _decodeParam(filePath, 'filePath'),
      );
      return shelf.Response.ok(served.bytes, headers: served.toHeaders());
    },
  );

  const sessionPath = '/api/v1/users/<userId>/providers/<providerId>/session';
  registry.addProtected2('GET', sessionPath, (request, user, id) async {
    if ((await providerSession.manifest(id))['receiveSession'] == true) {
      final status = await providerSession.invoke(
        parsePositiveInt(user, 'userId'),
        id,
        'sessionStatus',
        {},
      );
      return jsonResponse(200, status);
    }
    final cookies = await providerSession
        .store(parsePositiveInt(user, 'userId'), id)
        .load();
    return jsonResponse(200, {
      'saved': cookies.isNotEmpty,
      'configured':
          cookies.isNotEmpty &&
          (await providerSession.manifest(id))['accountUnavailable'] == null,
      'cookieCount': cookies.length,
    });
  });
  registry.addProtected2('PUT', sessionPath, (request, user, id) async {
    final body = await readJsonObject(request);
    final descriptor = await providerSession.manifest(id);
    if (descriptor['accountUnavailable'] case final String reason) {
      throw ServiceUnavailableError(reason);
    }
    final raw = body['cookies'];
    if (raw is! String && raw is! List) {
      throw const ValidationError('Expected cookies.');
    }
    final count = await providerSession.save(
      parsePositiveInt(user, 'userId'),
      id,
      descriptor['receiveSession'] == true
          ? jsonEncode(body)
          : raw is String
          ? raw
          : jsonEncode(raw),
    );
    return jsonResponse(200, {'configured': true, 'cookieCount': count});
  });
  registry.addProtected2('DELETE', sessionPath, (request, user, id) async {
    final descriptor = await providerSession.manifest(id);
    if (descriptor['receiveSession'] == true) {
      await providerSession.invoke(
        parsePositiveInt(user, 'userId'),
        id,
        'revokeSession',
        {},
      );
    }
    await providerSession.store(parsePositiveInt(user, 'userId'), id).clear();
    return jsonResponse(200, {'configured': false, 'cookieCount': 0});
  });
  registry.addProtected2(
    'GET',
    '/api/v1/users/<userId>/providers/<providerId>/purchases',
    (request, user, id) async {
      final descriptor = await providerSession.manifest(id);
      if (descriptor['accountUnavailable'] case final String reason) {
        throw ServiceUnavailableError(reason);
      }
      final items = await providerSession.items(
        parsePositiveInt(user, 'userId'),
        id,
        'purchases',
        query: request.url.queryParameters['query'],
      );
      return jsonResponse(200, {
        'items': items.where((item) => item['mediaType'] == 'audio').toList(),
      });
    },
  );
}

String _decodeParam(String raw, String name) {
  try {
    return Uri.decodeComponent(raw);
  } on ArgumentError {
    throw ValidationError('Invalid URL encoding in "$name".');
  } on FormatException {
    throw ValidationError('Invalid URL encoding in "$name".');
  }
}
