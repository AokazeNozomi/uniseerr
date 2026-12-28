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
    return jsonResponse(
      authService.buildAuthStatus(authRequestContextFromShelf(request)),
    );
  });

  routes.post('/api/v1/auth/setup', (shelf.Request request) async {
    final body = await readJsonObject(request);
    final issued = await authService.setupInitialAdmin(
      request: authRequestContextFromShelf(request),
      username: PortalSerializers.requireString(body, 'username'),
      password: PortalSerializers.requireRawString(body, 'password'),
      displayName: PortalSerializers.optionalString(body, 'displayName'),
      email: PortalSerializers.optionalString(body, 'email'),
    );
    return jsonResponse(
      authService.buildSessionPayload(issued, quotaUsed: 0),
      statusCode: 201,
      extraHeaders: <String, Object>{'set-cookie': issued.sessionCookie},
    );
  });

  routes.post('/api/v1/auth/login', (shelf.Request request) async {
    final body = await readJsonObject(request);
    final issued = await authService.loginLocal(
      request: authRequestContextFromShelf(request),
      username: PortalSerializers.requireString(body, 'username'),
      password: PortalSerializers.requireRawString(body, 'password'),
    );
    return jsonResponse(
      authService.buildSessionPayload(issued),
      extraHeaders: <String, Object>{'set-cookie': issued.sessionCookie},
    );
  });

  routes.post('/api/v1/auth/logout', (shelf.Request request) {
    final context = authRequestContextFromShelf(request);
    authService.requireAuth(context);
    final clearCookie = authService.logout(context);
    return noContentResponse(
      extraHeaders: <String, Object>{'set-cookie': clearCookie},
    );
  });

  routes.get('/api/v1/auth/oidc/login', (shelf.Request request) async {
    final redirect = await authService.startOidcLogin(
      request: authRequestContextFromShelf(request),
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
      request: authRequestContextFromShelf(request),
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
    final auth = authService.requireInteractiveAuth(
      authRequestContextFromShelf(request),
    );
    return jsonResponse(<String, Object?>{
      'items': authService.listPersonalApiKeys(auth.user),
    });
  });

  routes.post('/api/v1/users/me/api-keys', (shelf.Request request) async {
    final auth = authService.requireInteractiveAuth(
      authRequestContextFromShelf(request),
    );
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
    final auth = authService.requireInteractiveAuth(
      authRequestContextFromShelf(request),
    );
    final apiKeyId = parsePositiveIntParam(id, 'id');
    authService.deletePersonalApiKey(user: auth.user, apiKeyId: apiKeyId);
    return noContentResponse();
  });
}
