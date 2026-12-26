import 'package:shelf/shelf.dart' as shelf;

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
  routes.get('/api/v1/requests', (shelf.Request request) {
    final auth = authService.requireAuth(request);
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      authService.database,
      authService.config,
    );
    final rawStatus = request.url.queryParameters['status'];
    final statusFilter = rawStatus != null && rawStatus.trim().isNotEmpty
        ? PortalSerializers.parseRequestStatusFilter(rawStatus)
        : null;
    final items = requestService.listRequests(
      viewer: auth.user,
      serverAllowAdult: serverAllowAdult,
      status: statusFilter,
    );
    return jsonResponse(<String, Object?>{'items': items});
  });

  routes.post('/api/v1/requests', (shelf.Request request) async {
    final auth = authService.requireAuth(request);
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      authService.database,
      authService.config,
    );
    final body = await readJsonObject(request);
    final created = await requestService.createRequest(
      requester: auth.user,
      serverAllowAdult: serverAllowAdult,
      payload: body,
    );
    return jsonResponse(created, statusCode: 201);
  });

  routes.post('/api/v1/requests/<id>/approve', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAdmin(request);
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      authService.database,
      authService.config,
    );
    final requestId = parsePositiveIntParam(id, 'id');
    final updated = await requestService.approveRequest(
      admin: auth.user,
      serverAllowAdult: serverAllowAdult,
      requestId: requestId,
    );
    return jsonResponse(updated);
  });

  routes.post('/api/v1/requests/<id>/decline', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAdmin(request);
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      authService.database,
      authService.config,
    );
    final requestId = parsePositiveIntParam(id, 'id');
    final updated = await requestService.declineRequest(
      admin: auth.user,
      serverAllowAdult: serverAllowAdult,
      requestId: requestId,
    );
    return jsonResponse(updated);
  });

  routes.post('/api/v1/requests/<id>/cancel', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAuth(request);
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      authService.database,
      authService.config,
    );
    final requestId = parsePositiveIntParam(id, 'id');
    final updated = await requestService.cancelRequest(
      actor: auth.user,
      serverAllowAdult: serverAllowAdult,
      requestId: requestId,
    );
    return jsonResponse(updated);
  });
}
