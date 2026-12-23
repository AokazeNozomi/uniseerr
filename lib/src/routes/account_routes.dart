import 'package:shelf/shelf.dart' as shelf;

import '../services/auth_service.dart';
import '../services/portal_serializers.dart';
import '../services/user_dlsite_service.dart';
import 'route_registry.dart';

/// Registers per-user DLsite session sync/revocation and purchase library routes.
void registerAccountRoutes(
  RouteRegistry routes, {
  required AuthService authService,
  required UserDlsiteService dlsiteService,
}) {
  routes.get('/api/v1/users/me/dlsite/session', (shelf.Request request) async {
    final auth = authService.requireAuth(request);
    final status = await dlsiteService.getSessionStatus(
      auth.user.id,
      allowAdult: auth.effectiveAllowAdult,
    );
    return jsonResponse(status);
  });

  routes.put('/api/v1/users/me/dlsite/session', (shelf.Request request) async {
    final auth = authService.requireAuth(request);
    final body = await readJsonObject(request, maxBytes: 512 * 1024);
    final rawCookie = PortalSerializers.requireString(body, 'cookie');
    final status = await dlsiteService.saveAndSyncSession(
      userId: auth.user.id,
      rawCookieInput: rawCookie,
      allowAdult: auth.effectiveAllowAdult,
    );
    return jsonResponse(status);
  });

  routes.delete('/api/v1/users/me/dlsite/session', (
    shelf.Request request,
  ) async {
    final auth = authService.requireAuth(request);
    await dlsiteService.clearAndRevokeSession(auth.user.id);
    return noContentResponse();
  });

  routes.get('/api/v1/dlsite/purchases', (shelf.Request request) async {
    final auth = authService.requireAuth(request);
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      authService.database,
      authService.config,
    );
    final items = await dlsiteService.listPurchasedWorks(
      userId: auth.user.id,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
      query: request.url.queryParameters['query'],
    );
    return jsonResponse(<String, Object?>{'items': items});
  });
}
