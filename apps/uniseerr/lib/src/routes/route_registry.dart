import 'dart:async';
import 'dart:io';

import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf_router/shelf_router.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../services/auth_service.dart';

/// Request context key populated by `UniseerrApp` when a custom
/// `directHostResolver` is supplied.
const String directHostContextKey = 'uniseerr.direct_host';

/// Request context marker set to `true` when a custom `directHostResolver`
/// ran for the request, so an explicit `null` return is preserved instead of
/// falling back to `shelf.io.connection_info`.
const String directHostResolvedContextKey = 'uniseerr.direct_host_resolved';

/// Extracts a transport-neutral [AuthRequestContext] from a [shelf.Request].
AuthRequestContext authRequestContextFromShelf(shelf.Request request) {
  final resolverRan = request.context[directHostResolvedContextKey] == true;
  final overrideHost = request.context[directHostContextKey];
  String? remoteAddress;
  if (resolverRan) {
    remoteAddress = overrideHost is String ? overrideHost : null;
  } else if (overrideHost is String) {
    remoteAddress = overrideHost;
  } else {
    final info = request.context['shelf.io.connection_info'];
    if (info is HttpConnectionInfo) {
      remoteAddress = info.remoteAddress.address;
    }
  }
  return AuthRequestContext(
    uri: request.requestedUri,
    headersAll: request.headersAll,
    remoteAddress: remoteAddress,
    queryParameters: request.url.queryParameters,
  );
}

/// Registers `shelf_router` handlers declaratively with typed auth wrappers
/// while tracking every HTTP route for OpenAPI parity verification via
/// [verifyOpenApiRouteCoverage].
class RouteRegistry {
  RouteRegistry({Router? router, this._authService})
    : router = router ?? Router();

  final Router router;
  final AuthService? _authService;
  final List<RegisteredRoute> _routes = <RegisteredRoute>[];

  /// Unmodifiable snapshot of all registered routes.
  List<RegisteredRoute> get routes =>
      List<RegisteredRoute>.unmodifiable(_routes);

  AuthService _requireAuthService() {
    final service = _authService;
    if (service == null) {
      throw StateError(
        'RouteRegistry requires authService to register authenticated routes.',
      );
    }
    return service;
  }

  /// Registers a route handler for [method] and [routePath].
  void add(String method, String routePath, Function handler) {
    final normalizedMethod = method.trim().toUpperCase();
    _routes.add(RegisteredRoute(method: normalizedMethod, path: routePath));
    router.add(normalizedMethod, routePath, handler);
  }

  void addPublic(
    String method,
    String routePath,
    FutureOr<shelf.Response> Function(shelf.Request request) handler,
  ) => add(method, routePath, handler);

  void addPublic1(
    String method,
    String routePath,
    FutureOr<shelf.Response> Function(shelf.Request request, String param1)
    handler,
  ) => add(method, routePath, handler);

  void addAuth(
    String method,
    String routePath,
    FutureOr<shelf.Response> Function(shelf.Request request, AuthContext auth)
    handler,
  ) {
    final service = _requireAuthService();
    add(
      method,
      routePath,
      (shelf.Request request) => handler(
        request,
        service.requireAuth(authRequestContextFromShelf(request)),
      ),
    );
  }

  void addAuth1(
    String method,
    String routePath,
    FutureOr<shelf.Response> Function(
      shelf.Request request,
      AuthContext auth,
      String param1,
    )
    handler,
  ) {
    final service = _requireAuthService();
    add(
      method,
      routePath,
      (shelf.Request request, String param1) => handler(
        request,
        service.requireAuth(authRequestContextFromShelf(request)),
        param1,
      ),
    );
  }

  void addAuth2(
    String method,
    String routePath,
    FutureOr<shelf.Response> Function(
      shelf.Request request,
      AuthContext auth,
      String param1,
      String param2,
    )
    handler,
  ) {
    final service = _requireAuthService();
    add(
      method,
      routePath,
      (shelf.Request request, String param1, String param2) => handler(
        request,
        service.requireAuth(authRequestContextFromShelf(request)),
        param1,
        param2,
      ),
    );
  }

  void addAuth3(
    String method,
    String routePath,
    FutureOr<shelf.Response> Function(
      shelf.Request request,
      AuthContext auth,
      String param1,
      String param2,
      String param3,
    )
    handler,
  ) {
    final service = _requireAuthService();
    add(
      method,
      routePath,
      (shelf.Request request, String param1, String param2, String param3) =>
          handler(
            request,
            service.requireAuth(authRequestContextFromShelf(request)),
            param1,
            param2,
            param3,
          ),
    );
  }

  void addInteractiveAuth(
    String method,
    String routePath,
    FutureOr<shelf.Response> Function(shelf.Request request, AuthContext auth)
    handler,
  ) {
    final service = _requireAuthService();
    add(
      method,
      routePath,
      (shelf.Request request) => handler(
        request,
        service.requireInteractiveAuth(authRequestContextFromShelf(request)),
      ),
    );
  }

  void addInteractiveAuth1(
    String method,
    String routePath,
    FutureOr<shelf.Response> Function(
      shelf.Request request,
      AuthContext auth,
      String param1,
    )
    handler,
  ) {
    final service = _requireAuthService();
    add(
      method,
      routePath,
      (shelf.Request request, String param1) => handler(
        request,
        service.requireInteractiveAuth(authRequestContextFromShelf(request)),
        param1,
      ),
    );
  }

  void addAdmin(
    String method,
    String routePath,
    FutureOr<shelf.Response> Function(shelf.Request request, AuthContext auth)
    handler,
  ) {
    final service = _requireAuthService();
    add(
      method,
      routePath,
      (shelf.Request request) => handler(
        request,
        service.requireAdmin(authRequestContextFromShelf(request)),
      ),
    );
  }

  void addAdmin1(
    String method,
    String routePath,
    FutureOr<shelf.Response> Function(
      shelf.Request request,
      AuthContext auth,
      String param1,
    )
    handler,
  ) {
    final service = _requireAuthService();
    add(
      method,
      routePath,
      (shelf.Request request, String param1) => handler(
        request,
        service.requireAdmin(authRequestContextFromShelf(request)),
        param1,
      ),
    );
  }

  void addAdmin2(
    String method,
    String routePath,
    FutureOr<shelf.Response> Function(
      shelf.Request request,
      AuthContext auth,
      String param1,
      String param2,
    )
    handler,
  ) {
    final service = _requireAuthService();
    add(
      method,
      routePath,
      (shelf.Request request, String param1, String param2) => handler(
        request,
        service.requireAdmin(authRequestContextFromShelf(request)),
        param1,
        param2,
      ),
    );
  }

  void addAdmin3(
    String method,
    String routePath,
    FutureOr<shelf.Response> Function(
      shelf.Request request,
      AuthContext auth,
      String param1,
      String param2,
      String param3,
    )
    handler,
  ) {
    final service = _requireAuthService();
    add(
      method,
      routePath,
      (shelf.Request request, String param1, String param2, String param3) =>
          handler(
            request,
            service.requireAdmin(authRequestContextFromShelf(request)),
            param1,
            param2,
            param3,
          ),
    );
  }
}
