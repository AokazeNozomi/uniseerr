import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_core/uniseerr_core.dart';

import '../services/auth_service.dart';
import '../services/portal_serializers.dart';
import 'route_registry.dart';

/// Registers authentication, OIDC PKCE callback, and personal API key routes.
void registerAuthRoutes(
  RouteRegistry routes, {
  required AuthService authService,
}) {
  routes
    ..addPublic(
      'GET',
      '/api/v1/auth/status',
      (request) => jsonResponse(
        200,
        authService.buildAuthStatus(authRequestContextFromShelf(request)),
      ),
    )
    ..addPublic('POST', '/api/v1/auth/setup', (request) async {
      final body = await readJsonObject(request);
      final issued = await authService.setupInitialAdmin(
        request: authRequestContextFromShelf(request),
        username: PortalSerializers.requireString(body, 'username'),
        password: PortalSerializers.requireRawString(body, 'password'),
        displayName: PortalSerializers.optionalString(body, 'displayName'),
        email: PortalSerializers.optionalString(body, 'email'),
      );
      return jsonResponse(
        201,
        authService.buildSessionPayload(issued, quotaUsed: 0),
        extraHeaders: <String, Object>{'set-cookie': issued.sessionCookie},
      );
    })
    ..addPublic('POST', '/api/v1/auth/login', (request) async {
      final body = await readJsonObject(request);
      final issued = await authService.loginLocal(
        request: authRequestContextFromShelf(request),
        username: PortalSerializers.requireString(body, 'username'),
        password: PortalSerializers.requireRawString(body, 'password'),
      );
      return jsonResponse(
        200,
        authService.buildSessionPayload(issued),
        extraHeaders: <String, Object>{'set-cookie': issued.sessionCookie},
      );
    })
    ..addAuth('POST', '/api/v1/auth/logout', (request, _) {
      final clearCookie = authService.logout(
        authRequestContextFromShelf(request),
      );
      return noContentResponse(
        extraHeaders: <String, Object>{'set-cookie': clearCookie},
      );
    })
    ..addPublic('GET', '/api/v1/auth/oidc/login', (request) async {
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
    })
    ..addPublic('GET', '/api/v1/auth/oidc/callback', (request) async {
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
    })
    ..addInteractiveAuth(
      'GET',
      '/api/v1/users/me/api-keys',
      (_, auth) => jsonResponse(200, <String, Object?>{
        'items': authService.listPersonalApiKeys(auth.user),
      }),
    )
    ..addInteractiveAuth('POST', '/api/v1/users/me/api-keys', (
      request,
      auth,
    ) async {
      final body = await readJsonObject(request);
      final created = authService.createPersonalApiKey(
        user: auth.user,
        name: PortalSerializers.requireString(body, 'name'),
      );
      return jsonResponse(201, created);
    })
    ..addInteractiveAuth1('DELETE', '/api/v1/users/me/api-keys/<id>', (
      _,
      auth,
      id,
    ) {
      final apiKeyId = parsePositiveIntParam(decodeRouteParam(id, 'id'), 'id');
      authService.deletePersonalApiKey(user: auth.user, apiKeyId: apiKeyId);
      return noContentResponse();
    });
}
