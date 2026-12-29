import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_core/uniseerr_core.dart';

import '../services/auth_service.dart';
import '../services/portal_serializers.dart';
import '../services/request_service.dart';
import 'route_registry.dart';

/// Registers media request lifecycle routes.
void registerRequestRoutes(
  RouteRegistry routes, {
  required AuthService authService,
  required RequestService requestService,
}) {
  routes.get('/api/v1/requests/options', (shelf.Request request) {
    final auth = authService.requireAuth(authRequestContextFromShelf(request));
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
      requestService.getRequestOptions(
        viewer: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        mediaType: mediaType,
        isAdult: isAdult,
      ),
    );
  });

  routes.post('/api/v1/requests/translate', (shelf.Request request) async {
    final auth = authService.requireAuth(authRequestContextFromShelf(request));
    final body = await readJsonObject(request);
    final created = await requestService.createTranslationRequest(
      requester: auth.user,
      serverAllowAdult: auth.serverAllowAdult,
      payload: body,
    );
    return jsonResponse(created, statusCode: 201);
  });

  routes.get('/api/v1/requests', (shelf.Request request) {
    final auth = authService.requireAuth(authRequestContextFromShelf(request));
    final rawStatus = request.url.queryParameters['status'];
    final statusFilter = rawStatus != null && rawStatus.trim().isNotEmpty
        ? PortalSerializers.parseRequestStatusFilter(rawStatus)
        : null;
    final items = requestService.listRequests(
      viewer: auth.user,
      serverAllowAdult: auth.serverAllowAdult,
      status: statusFilter,
    );
    return jsonResponse(<String, Object?>{'items': items});
  });

  routes.post('/api/v1/requests', (shelf.Request request) async {
    final auth = authService.requireAuth(authRequestContextFromShelf(request));
    final body = await readJsonObject(request);
    final created = await requestService.createRequest(
      requester: auth.user,
      serverAllowAdult: auth.serverAllowAdult,
      payload: body,
    );
    return jsonResponse(created, statusCode: 201);
  });

  routes.patch('/api/v1/requests/<id>', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final requestId = parsePositiveIntParam(id, 'id');
    final body = await readJsonObject(request);
    final updated = requestService.updateRequest(
      admin: auth.user,
      serverAllowAdult: auth.serverAllowAdult,
      requestId: requestId,
      payload: body,
    );
    return jsonResponse(updated);
  });

  routes.delete('/api/v1/requests/<id>', (shelf.Request request, String id) {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final requestId = parsePositiveIntParam(id, 'id');
    requestService.deleteRequest(
      admin: auth.user,
      serverAllowAdult: auth.serverAllowAdult,
      requestId: requestId,
    );
    return noContentResponse();
  });

  routes.post('/api/v1/requests/<id>/translate', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAuth(authRequestContextFromShelf(request));
    final requestId = parsePositiveIntParam(id, 'id');
    final updated = await requestService.requestTranslationForExisting(
      actor: auth.user,
      serverAllowAdult: auth.serverAllowAdult,
      requestId: requestId,
    );
    return jsonResponse(updated);
  });

  routes.post('/api/v1/requests/<id>/approve', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final requestId = parsePositiveIntParam(id, 'id');
    final body = await readJsonObject(request);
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
    return jsonResponse(updated);
  });

  routes.post('/api/v1/requests/<id>/dispatch', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final requestId = parsePositiveIntParam(id, 'id');
    final body = await readJsonObject(request);
    final updated = await requestService.dispatchRequest(
      admin: auth.user,
      serverAllowAdult: auth.serverAllowAdult,
      requestId: requestId,
      payload: body,
    );
    return jsonResponse(updated);
  });

  routes.post('/api/v1/requests/<id>/decline', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final requestId = parsePositiveIntParam(id, 'id');
    final updated = await requestService.declineRequest(
      admin: auth.user,
      serverAllowAdult: auth.serverAllowAdult,
      requestId: requestId,
    );
    return jsonResponse(updated);
  });

  routes.post('/api/v1/requests/<id>/cancel', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAuth(authRequestContextFromShelf(request));
    final requestId = parsePositiveIntParam(id, 'id');
    final updated = await requestService.cancelRequest(
      actor: auth.user,
      serverAllowAdult: auth.serverAllowAdult,
      requestId: requestId,
    );
    return jsonResponse(updated);
  });
}
