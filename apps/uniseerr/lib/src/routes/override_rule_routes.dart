import 'package:shelf/shelf.dart' as shelf;

import '../domain/adult_policy.dart';
import '../services/auth_service.dart';
import '../services/override_rule_service.dart';
import 'route_registry.dart';

/// Registers administrator routes for request routing override rules.
void registerOverrideRuleRoutes(
  RouteRegistry routes, {
  required AuthService authService,
  required OverrideRuleService overrideRuleService,
}) {
  routes.get('/api/v1/override-rules', (shelf.Request request) {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final allowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: auth.serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
    );
    return jsonResponse(<String, Object?>{
      'items': overrideRuleService.listRules(allowAdult: allowAdult),
    });
  });

  routes.post('/api/v1/override-rules', (shelf.Request request) async {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final body = await readJsonObject(request);
    final created = overrideRuleService.createRule(
      admin: auth.user,
      serverAllowAdult: auth.serverAllowAdult,
      payload: body,
    );
    return jsonResponse(created, statusCode: 201);
  });

  routes.patch('/api/v1/override-rules/<id>', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final ruleId = parsePositiveIntParam(id, 'id');
    final body = await readJsonObject(request);
    final updated = overrideRuleService.updateRule(
      admin: auth.user,
      serverAllowAdult: auth.serverAllowAdult,
      ruleId: ruleId,
      payload: body,
    );
    return jsonResponse(updated);
  });

  routes.delete('/api/v1/override-rules/<id>', (
    shelf.Request request,
    String id,
  ) {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final ruleId = parsePositiveIntParam(id, 'id');
    overrideRuleService.deleteRule(
      admin: auth.user,
      serverAllowAdult: auth.serverAllowAdult,
      ruleId: ruleId,
    );
    return noContentResponse();
  });
}
