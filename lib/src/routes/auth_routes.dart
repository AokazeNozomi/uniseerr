import 'package:shelf/shelf.dart' as shelf;

import '../services/auth_service.dart';
import '../services/portal_serializers.dart';
import 'route_registry.dart';

/// Registers authentication, OIDC PKCE callback, and personal API key routes.
void registerAuthRoutes(
  RouteRegistry routes, {
  required AuthService authService,
}) {
  routes.get('/api/v1/auth/status', (shelf.Request request) {
    return jsonResponse(authService.buildAuthStatus(request));
  });

  routes.post('/api/v1/auth/setup', (shelf.Request request) async {
    final body = await readJsonObject(request);
    final issued = await authService.setupInitialAdmin(
      request: request,
      username: PortalSerializers.requireString(body, 'username'),
      password: PortalSerializers.requireString(body, 'password'),
      displayName: PortalSerializers.optionalString(body, 'displayName'),
      email: PortalSerializers.optionalString(body, 'email'),
    );
    final defaultQuota = PortalSerializers.readDefaultQuota(
      authService.database,
    );
    return jsonResponse(
      <String, Object?>{
        'user': PortalSerializers.userProfile(
          issued.user,
          quotaUsed: 0,
          defaultQuota: defaultQuota,
        ),
        'effectiveAllowAdult': issued.effectiveAllowAdult,
      },
      statusCode: 201,
      extraHeaders: <String, Object>{'set-cookie': issued.sessionCookie},
    );
  });

  routes.post('/api/v1/auth/login', (shelf.Request request) async {
    final body = await readJsonObject(request);
    final issued = await authService.loginLocal(
      request: request,
      username: PortalSerializers.requireString(body, 'username'),
      password: PortalSerializers.requireString(body, 'password'),
    );
    final defaultQuota = PortalSerializers.readDefaultQuota(
      authService.database,
    );
    return jsonResponse(
      <String, Object?>{
        'user': PortalSerializers.userProfile(
          issued.user,
          quotaUsed: authService.countUserQuotaUsed(issued.user),
          defaultQuota: defaultQuota,
        ),
        'effectiveAllowAdult': issued.effectiveAllowAdult,
      },
      extraHeaders: <String, Object>{'set-cookie': issued.sessionCookie},
    );
  });

  routes.post('/api/v1/auth/logout', (shelf.Request request) {
    authService.requireAuth(request);
    final clearCookie = authService.logout(request);
    return noContentResponse(
      extraHeaders: <String, Object>{'set-cookie': clearCookie},
    );
  });

  routes.get('/api/v1/auth/oidc/login', (shelf.Request request) async {
    final redirect = await authService.startOidcLogin(
      request: request,
      redirectPath: request.url.queryParameters['redirect'],
    );
    return shelf.Response.found(
      redirect.authorizationUri.toString(),
      headers: <String, Object>{
        'set-cookie': redirect.browserBindingCookie,
        'cache-control': 'no-store',
      },
    );
  });

  routes.get('/api/v1/auth/oidc/callback', (shelf.Request request) async {
    final query = request.url.queryParameters;
    final result = await authService.handleOidcCallback(
      request: request,
      code: query['code'],
      state: query['state'],
      error: query['error'],
    );
    return shelf.Response.found(
      result.redirectPath,
      headers: <String, Object>{
        'set-cookie': <String>[
          result.session.sessionCookie,
          result.clearBrowserBindingCookie,
        ],
        'cache-control': 'no-store',
      },
    );
  });

  routes.get('/api/v1/users/me/api-keys', (shelf.Request request) {
    final auth = authService.requireInteractiveAuth(request);
    return jsonResponse(<String, Object?>{
      'items': authService.listPersonalApiKeys(auth.user),
    });
  });

  routes.post('/api/v1/users/me/api-keys', (shelf.Request request) async {
    final auth = authService.requireInteractiveAuth(request);
    final body = await readJsonObject(request);
    final created = authService.createPersonalApiKey(
      user: auth.user,
      name: PortalSerializers.requireString(body, 'name'),
    );
    return jsonResponse(created, statusCode: 201);
  });

  routes.delete('/api/v1/users/me/api-keys/<id>', (
    shelf.Request request,
    String id,
  ) {
    final auth = authService.requireInteractiveAuth(request);
    final apiKeyId = parsePositiveIntParam(id, 'id');
    authService.deletePersonalApiKey(user: auth.user, apiKeyId: apiKeyId);
    return noContentResponse();
  });
}
