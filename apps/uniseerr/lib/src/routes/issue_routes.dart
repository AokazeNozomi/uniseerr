import 'package:shelf/shelf.dart' as shelf;

import '../services/auth_service.dart';
import '../services/issue_service.dart';
import 'route_registry.dart';

/// Registers media issue reporting, comment thread, and resolution routes.
void registerIssueRoutes(
  RouteRegistry routes, {
  required AuthService authService,
  required IssueService issueService,
}) {
  routes.get('/api/v1/issues', (shelf.Request request) {
    final auth = authService.requireAuth(authRequestContextFromShelf(request));
    final items = issueService.listIssues(
      viewer: auth.user,
      serverAllowAdult: auth.serverAllowAdult,
      statusRaw: request.url.queryParameters['status'],
      issueTypeRaw: request.url.queryParameters['issueType'],
    );
    return jsonResponse(<String, Object?>{'items': items});
  });

  routes.post('/api/v1/issues', (shelf.Request request) async {
    final auth = authService.requireAuth(authRequestContextFromShelf(request));
    final body = await readJsonObject(request);
    final created = await issueService.createIssue(
      reporter: auth.user,
      serverAllowAdult: auth.serverAllowAdult,
      payload: body,
    );
    return jsonResponse(created, statusCode: 201);
  });

  routes.get('/api/v1/issues/<id>', (shelf.Request request, String id) {
    final auth = authService.requireAuth(authRequestContextFromShelf(request));
    final issueId = parsePositiveIntParam(id, 'id');
    return jsonResponse(
      issueService.getIssue(
        viewer: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        issueId: issueId,
      ),
    );
  });

  routes.post('/api/v1/issues/<id>/comments', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAuth(authRequestContextFromShelf(request));
    final issueId = parsePositiveIntParam(id, 'id');
    final body = await readJsonObject(request);
    final created = await issueService.addComment(
      actor: auth.user,
      serverAllowAdult: auth.serverAllowAdult,
      issueId: issueId,
      payload: body,
    );
    return jsonResponse(created, statusCode: 201);
  });

  routes.post('/api/v1/issues/<id>/status', (
    shelf.Request request,
    String id,
  ) async {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final issueId = parsePositiveIntParam(id, 'id');
    final body = await readJsonObject(request);
    final updated = await issueService.updateIssueStatus(
      admin: auth.user,
      serverAllowAdult: auth.serverAllowAdult,
      issueId: issueId,
      payload: body,
    );
    return jsonResponse(updated);
  });

  routes.delete('/api/v1/issues/<id>', (shelf.Request request, String id) {
    final auth = authService.requireAdmin(authRequestContextFromShelf(request));
    final issueId = parsePositiveIntParam(id, 'id');
    issueService.deleteIssue(
      admin: auth.user,
      serverAllowAdult: auth.serverAllowAdult,
      issueId: issueId,
    );
    return noContentResponse();
  });
}
