import 'package:uniseerr_core/uniseerr_core.dart';

import '../services/portal_serializers.dart';
import '../services/request_service.dart';
import 'route_registry.dart';

/// Registers media request lifecycle routes.
void registerRequestRoutes(
  RouteRegistry routes, {
  required RequestService requestService,
}) {
  routes
    ..addAuth('GET', '/api/v1/requests/options', (request, auth) {
      final rawMediaType = request.url.queryParameters['mediaType'];
      if (rawMediaType == null || rawMediaType.trim().isEmpty) {
        throw const ValidationError('Query parameter "mediaType" is required.');
      }
      final mediaType = PortalSerializers.parseMediaType(rawMediaType);
      final rawIsAdult = request.url.queryParameters['isAdult'];
      final bool isAdult;
      if (rawIsAdult == null || rawIsAdult.trim().isEmpty) {
        isAdult = false;
      } else if (rawIsAdult.trim().toLowerCase() == 'true') {
        isAdult = true;
      } else if (rawIsAdult.trim().toLowerCase() == 'false') {
        isAdult = false;
      } else {
        throw const ValidationError(
          'Query parameter "isAdult" must be "true" or "false".',
        );
      }
      return jsonResponse(
        200,
        requestService.getRequestOptions(
          viewer: auth.user,
          serverAllowAdult: auth.serverAllowAdult,
          mediaType: mediaType,
          isAdult: isAdult,
        ),
      );
    })
    ..addAuth('POST', '/api/v1/requests/translate', (request, auth) async {
      final body = await readJsonObject(request);
      final created = await requestService.createTranslationRequest(
        requester: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        payload: body,
      );
      return jsonResponse(201, created);
    })
    ..addAuth('GET', '/api/v1/requests', (request, auth) {
      final query = request.url.queryParameters;
      final limit = parseBoundedIntQueryParam(
        query,
        'limit',
        defaultValue: RequestService.defaultRequestsPageLimit,
        min: 1,
        max: RequestService.maxRequestsPageLimit,
      );
      final offset = parseBoundedIntQueryParam(
        query,
        'offset',
        defaultValue: 0,
        min: 0,
      );
      final page = requestService.listRequests(
        viewer: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        statusRaw: query['status'],
        query: query['q'],
        limit: limit,
        offset: offset,
      );
      return jsonResponse(200, page);
    })
    ..addAuth('POST', '/api/v1/requests', (request, auth) async {
      final body = await readJsonObject(request);
      final created = await requestService.createRequest(
        requester: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        payload: body,
      );
      return jsonResponse(201, created);
    })
    ..addAdmin1('PATCH', '/api/v1/requests/<id>', (request, auth, id) async {
      final requestId = parsePositiveIntParam(decodeRouteParam(id, 'id'), 'id');
      final body = await readJsonObject(request);
      final updated = requestService.updateRequest(
        admin: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        requestId: requestId,
        payload: body,
      );
      return jsonResponse(200, updated);
    })
    ..addAdmin1('DELETE', '/api/v1/requests/<id>', (_, auth, id) {
      final requestId = parsePositiveIntParam(decodeRouteParam(id, 'id'), 'id');
      requestService.deleteRequest(
        admin: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        requestId: requestId,
      );
      return noContentResponse();
    })
    ..addAuth1('POST', '/api/v1/requests/<id>/translate', (_, auth, id) async {
      final requestId = parsePositiveIntParam(decodeRouteParam(id, 'id'), 'id');
      final updated = await requestService.requestTranslationForExisting(
        actor: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        requestId: requestId,
      );
      return jsonResponse(200, updated);
    })
    ..addAdmin1('POST', '/api/v1/requests/<id>/approve', (
      request,
      auth,
      id,
    ) async {
      final requestId = parsePositiveIntParam(decodeRouteParam(id, 'id'), 'id');
      final body = await readJsonObject(request, allowEmpty: true);
      final rawTarget = body['targetInstanceId'];
      String? targetInstanceId;
      if (body.containsKey('targetInstanceId') && rawTarget != null) {
        if (rawTarget is! String || rawTarget.trim().isEmpty) {
          throw const ValidationError(
            'Field "targetInstanceId" must be a non-empty string.',
          );
        }
        targetInstanceId = rawTarget.trim();
      }
      final updated = await requestService.approveRequest(
        admin: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        requestId: requestId,
        targetInstanceId: targetInstanceId,
      );
      return jsonResponse(200, updated);
    })
    ..addAdmin1('POST', '/api/v1/requests/<id>/dispatch', (
      request,
      auth,
      id,
    ) async {
      final requestId = parsePositiveIntParam(decodeRouteParam(id, 'id'), 'id');
      final body = await readJsonObject(request, allowEmpty: true);
      final updated = await requestService.dispatchRequest(
        admin: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        requestId: requestId,
        payload: body,
      );
      return jsonResponse(200, updated);
    })
    ..addAdmin1('POST', '/api/v1/requests/<id>/decline', (_, auth, id) async {
      final requestId = parsePositiveIntParam(decodeRouteParam(id, 'id'), 'id');
      final updated = await requestService.declineRequest(
        admin: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        requestId: requestId,
      );
      return jsonResponse(200, updated);
    })
    ..addAuth1('POST', '/api/v1/requests/<id>/cancel', (_, auth, id) async {
      final requestId = parsePositiveIntParam(decodeRouteParam(id, 'id'), 'id');
      final updated = await requestService.cancelRequest(
        actor: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        requestId: requestId,
      );
      return jsonResponse(200, updated);
    });
}
