import 'package:uniseerr_core/uniseerr_core.dart';

import '../services/override_rule_service.dart';
import 'route_registry.dart';

/// Registers administrator routes for request routing override rules.
void registerOverrideRuleRoutes(
  RouteRegistry routes, {
  required OverrideRuleService overrideRuleService,
}) {
  routes
    ..addAdmin(
      'GET',
      '/api/v1/override-rules',
      (_, auth) => jsonResponse(200, <String, Object?>{
        'items': overrideRuleService.listRules(
          allowAdult: auth.effectiveAllowAdult,
        ),
      }),
    )
    ..addAdmin('POST', '/api/v1/override-rules', (request, auth) async {
      final body = await readJsonObject(request);
      final created = overrideRuleService.createRule(
        admin: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        payload: body,
      );
      return jsonResponse(201, created);
    })
    ..addAdmin1('PATCH', '/api/v1/override-rules/<id>', (
      request,
      auth,
      id,
    ) async {
      final ruleId = parsePositiveIntParam(decodeRouteParam(id, 'id'), 'id');
      final body = await readJsonObject(request);
      final updated = overrideRuleService.updateRule(
        admin: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        ruleId: ruleId,
        payload: body,
      );
      return jsonResponse(200, updated);
    })
    ..addAdmin1('DELETE', '/api/v1/override-rules/<id>', (_, auth, id) {
      final ruleId = parsePositiveIntParam(decodeRouteParam(id, 'id'), 'id');
      overrideRuleService.deleteRule(
        admin: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        ruleId: ruleId,
      );
      return noContentResponse();
    });
}
