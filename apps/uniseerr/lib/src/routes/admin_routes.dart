import 'package:uniseerr_core/uniseerr_core.dart';

import '../services/admin_service.dart';
import 'route_registry.dart';

/// Registers administrator routes for global settings, service instances, and
/// user permissions/quotas.
void registerAdminRoutes(
  RouteRegistry routes, {
  required AdminService adminService,
}) {
  routes
    ..addAdmin(
      'GET',
      '/api/v1/settings',
      (_, _) => jsonResponse(200, adminService.getSettings()),
    )
    ..addAdmin('PATCH', '/api/v1/settings', (request, _) async {
      final body = await readJsonObject(request);
      return jsonResponse(200, adminService.updateSettings(body));
    })
    ..addAdmin(
      'GET',
      '/api/v1/instances',
      (_, _) => jsonResponse(200, <String, Object?>{
        'items': adminService.listInstances(),
      }),
    )
    ..addAdmin('POST', '/api/v1/instances', (request, _) async {
      final body = await readJsonObject(request);
      return jsonResponse(201, adminService.createInstance(body));
    })
    ..addAdmin1('PATCH', '/api/v1/instances/<id>', (request, _, id) async {
      final body = await readJsonObject(request);
      return jsonResponse(
        200,
        adminService.updateInstance(decodeRouteParam(id, 'id'), body),
      );
    })
    ..addAdmin1('DELETE', '/api/v1/instances/<id>', (_, _, id) {
      adminService.deleteInstance(decodeRouteParam(id, 'id'));
      return noContentResponse();
    })
    ..addAdmin1('POST', '/api/v1/instances/<id>/test', (_, _, id) async {
      final result = await adminService.testInstanceConnection(
        decodeRouteParam(id, 'id'),
      );
      return jsonResponse(200, result);
    })
    ..addAdmin1('GET', '/api/v1/instances/<id>/options', (_, _, id) async {
      final result = await adminService.getInstanceOptions(
        decodeRouteParam(id, 'id'),
      );
      return jsonResponse(200, result);
    })
    ..addAdmin(
      'GET',
      '/api/v1/users',
      (_, _) => jsonResponse(200, <String, Object?>{
        'items': adminService.listUsers(),
      }),
    )
    ..addAdmin1('PATCH', '/api/v1/users/<id>', (request, admin, id) async {
      final userId = parsePositiveIntParam(decodeRouteParam(id, 'id'), 'id');
      final body = await readJsonObject(request);
      return jsonResponse(
        200,
        adminService.updateUser(admin: admin.user, userId: userId, body: body),
      );
    });
}
