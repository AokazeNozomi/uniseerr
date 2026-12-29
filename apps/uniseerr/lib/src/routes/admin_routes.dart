import 'package:shelf/shelf.dart' as shelf;

import '../services/admin_service.dart';
import '../services/auth_service.dart';
import 'route_registry.dart';

/// Registers administrator routes for global settings, service instances, and
/// user permissions/quotas.
void registerAdminRoutes(
  RouteRegistry routes, {
  required AuthService authService,
  required AdminService adminService,
}) {
  routes.get('/api/v1/settings', (shelf.Request request) {
    authService.requireAdmin(authRequestContextFromShelf(request));
    return jsonResponse(adminService.getSettings());
  });

  routes.patch('/api/v1/settings', (shelf.Request request) async {
    authService.requireAdmin(authRequestContextFromShelf(request));
    final body = await readJsonObject(request);
    return jsonResponse(adminService.updateSettings(body));
  });

  routes.get('/api/v1/instances', (shelf.Request request) {
    authService.requireAdmin(authRequestContextFromShelf(request));
    return jsonResponse(<String, Object?>{
      'items': adminService.listInstances(),
    });
  });

  routes.post('/api/v1/instances', (shelf.Request request) async {
    authService.requireAdmin(authRequestContextFromShelf(request));
    final body = await readJsonObject(request);
    return jsonResponse(adminService.createInstance(body), statusCode: 201);
  });

  routes.patch('/api/v1/instances/<id>', (
    shelf.Request request,
    String id,
  ) async {
    authService.requireAdmin(authRequestContextFromShelf(request));
    final body = await readJsonObject(request);
    return jsonResponse(
      adminService.updateInstance(decodePathParam(id, 'id'), body),
    );
  });

  routes.delete('/api/v1/instances/<id>', (shelf.Request request, String id) {
    authService.requireAdmin(authRequestContextFromShelf(request));
    adminService.deleteInstance(decodePathParam(id, 'id'));
    return noContentResponse();
  });

  routes.post('/api/v1/instances/<id>/test', (
    shelf.Request request,
    String id,
  ) async {
    authService.requireAdmin(authRequestContextFromShelf(request));
    final result = await adminService.testInstanceConnection(
      decodePathParam(id, 'id'),
    );
    return jsonResponse(result);
  });

  routes.get('/api/v1/instances/<id>/options', (
    shelf.Request request,
    String id,
  ) async {
    authService.requireAdmin(authRequestContextFromShelf(request));
    final result = await adminService.getInstanceOptions(
      decodePathParam(id, 'id'),
    );
    return jsonResponse(result);
  });

  routes.get('/api/v1/users', (shelf.Request request) {
    authService.requireAdmin(authRequestContextFromShelf(request));
    return jsonResponse(<String, Object?>{'items': adminService.listUsers()});
  });

  routes.patch('/api/v1/users/<id>', (shelf.Request request, String id) async {
    final admin = authService.requireAdmin(
      authRequestContextFromShelf(request),
    );
    final userId = parsePositiveIntParam(decodePathParam(id, 'id'), 'id');
    final body = await readJsonObject(request);
    return jsonResponse(
      adminService.updateUser(admin: admin.user, userId: userId, body: body),
    );
  });
}
