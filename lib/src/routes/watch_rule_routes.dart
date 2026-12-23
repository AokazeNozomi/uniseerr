import 'package:shelf/shelf.dart' as shelf;

import '../services/auth_service.dart';
import '../services/portal_serializers.dart';
import '../services/watch_rule_service.dart';
import 'route_registry.dart';

/// Registers automated watch rule CRUD and execution routes.
void registerWatchRuleRoutes(
  RouteRegistry routes, {
  required AuthService authService,
  required WatchRuleService watchRuleService,
}) {
  routes.get('/api/v1/watch-rules', (shelf.Request request) {
    final auth = authService.requireAuth(request);
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      authService.database,
      authService.config,
    );
    final items = watchRuleService.listRules(
      viewer: auth.user,
      serverAllowAdult: serverAllowAdult,
    );
    return jsonResponse(<String, Object?>{'items': items});
  });

  routes.post('/api/v1/watch-rules', (shelf.Request request) async {
    final auth = authService.requireAuth(request);
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      authService.database,
      authService.config,
    );
    final body = await readJsonObject(request);
    final created = watchRuleService.createRule(
      owner: auth.user,
      serverAllowAdult: serverAllowAdult,
      payload: body,
    );
    return jsonResponse(created, statusCode: 201);
  });

  routes.patch('/api/v1/watch-rules/<id>', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAuth(request);
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      authService.database,
      authService.config,
    );
    final ruleId = parsePositiveIntParam(id, 'id');
    final body = await readJsonObject(request);
    final updated = watchRuleService.updateRule(
      actor: auth.user,
      serverAllowAdult: serverAllowAdult,
      ruleId: ruleId,
      payload: body,
    );
    return jsonResponse(updated);
  });

  routes.delete('/api/v1/watch-rules/<id>', (shelf.Request request, String id) {
    final auth = authService.requireAuth(request);
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      authService.database,
      authService.config,
    );
    final ruleId = parsePositiveIntParam(id, 'id');
    watchRuleService.deleteRule(
      actor: auth.user,
      serverAllowAdult: serverAllowAdult,
      ruleId: ruleId,
    );
    return noContentResponse();
  });

  routes.post('/api/v1/watch-rules/<id>/run', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAuth(request);
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      authService.database,
      authService.config,
    );
    final ruleId = parsePositiveIntParam(id, 'id');
    final result = await watchRuleService.runRule(
      actor: auth.user,
      serverAllowAdult: serverAllowAdult,
      ruleId: ruleId,
    );
    return jsonResponse(result);
  });
}
