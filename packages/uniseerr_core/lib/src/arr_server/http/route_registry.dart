import 'dart:async';

import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf_router/shelf_router.dart';

import '../../errors/domain_errors.dart';
import '../../openapi/route_coverage.dart';
import '../auth/auth_service.dart';

typedef RouteHandler1 = FutureOr<shelf.Response> Function(
  shelf.Request request,
  String parameter1,
);
typedef RouteHandler2 = FutureOr<shelf.Response> Function(
  shelf.Request request,
  String parameter1,
  String parameter2,
);

/// Pairs `shelf_router.Router` registration with automatic [RegisteredRoute]
/// recording so OpenAPI coverage tests verify the exact live route table.
final class RouteRegistry {
  RouteRegistry({
    required this.router,
    required this.authService,
    this.principalContextKey = 'arr.principal',
  });

  final Router router;
  final AuthService authService;
  final String principalContextKey;
  final List<RegisteredRoute> _routes = <RegisteredRoute>[];

  List<RegisteredRoute> get routes =>
      List<RegisteredRoute>.unmodifiable(_routes);

  /// Registers an unauthenticated route.
  void addPublic(String method, String routePath, shelf.Handler handler) {
    final normalizedMethod = method.toUpperCase();
    _routes.add(RegisteredRoute(method: normalizedMethod, path: routePath));
    router.add(normalizedMethod, routePath, handler);
  }

  /// Registers an authenticated route with zero path parameters.
  ///
  /// Machine `X-Api-Key` / `Bearer` principals are denied with `403` unless
  /// [allowApiKey] is explicitly set to `true`.
  void addProtected(
    String method,
    String routePath,
    shelf.Handler handler, {
    bool allowApiKey = false,
  }) {
    final normalizedMethod = method.toUpperCase();
    _routes.add(RegisteredRoute(method: normalizedMethod, path: routePath));
    router.add(normalizedMethod, routePath, (shelf.Request request) async {
      return handler(_attachPrincipal(request, allowApiKey: allowApiKey));
    });
  }

  /// Registers an authenticated route with one path parameter.
  ///
  /// Machine `X-Api-Key` / `Bearer` principals are denied with `403` unless
  /// [allowApiKey] is explicitly set to `true`.
  void addProtected1(
    String method,
    String routePath,
    RouteHandler1 handler, {
    bool allowApiKey = false,
  }) {
    final normalizedMethod = method.toUpperCase();
    _routes.add(RegisteredRoute(method: normalizedMethod, path: routePath));
    router.add(normalizedMethod, routePath, (
      shelf.Request request,
      String parameter1,
    ) async {
      return handler(
        _attachPrincipal(request, allowApiKey: allowApiKey),
        parameter1,
      );
    });
  }

  /// Registers an authenticated route with two path parameters.
  ///
  /// Machine `X-Api-Key` / `Bearer` principals are denied with `403` unless
  /// [allowApiKey] is explicitly set to `true`.
  void addProtected2(
    String method,
    String routePath,
    RouteHandler2 handler, {
    bool allowApiKey = false,
  }) {
    final normalizedMethod = method.toUpperCase();
    _routes.add(RegisteredRoute(method: normalizedMethod, path: routePath));
    router.add(normalizedMethod, routePath, (
      shelf.Request request,
      String parameter1,
      String parameter2,
    ) async {
      return handler(
        _attachPrincipal(request, allowApiKey: allowApiKey),
        parameter1,
        parameter2,
      );
    });
  }

  shelf.Request _attachPrincipal(
    shelf.Request request, {
    required bool allowApiKey,
  }) {
    final principal = authService.authenticate(request);
    if (!allowApiKey && principal.kind == AuthPrincipalKind.apiKey) {
      throw const ForbiddenError(
        'API key access is restricted to Fulfillment status and request endpoints.',
        code: 'api_key_scope_denied',
      );
    }
    return request.change(
      context: <String, Object>{principalContextKey: principal},
    );
  }
}

/// Extracts a list query parameter supporting both repeated (`?ids=a&ids=b`)
/// and comma-separated (`?ids=a,b`) forms.
List<String> readListQueryParameter(shelf.Request request, String name) {
  final values = request.requestedUri.queryParametersAll[name];
  if (values == null || values.isEmpty) {
    return const <String>[];
  }
  final result = <String>[];
  for (final raw in values) {
    for (final segment in raw.split(',')) {
      final trimmed = segment.trim();
      if (trimmed.isNotEmpty) {
        result.add(trimmed);
      }
    }
  }
  return result;
}
