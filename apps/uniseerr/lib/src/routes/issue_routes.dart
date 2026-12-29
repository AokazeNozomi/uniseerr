import 'package:uniseerr_core/uniseerr_core.dart';

import '../services/issue_service.dart';
import 'route_registry.dart';

/// Registers media issue reporting, comment thread, and resolution routes.
void registerIssueRoutes(
  RouteRegistry routes, {
  required IssueService issueService,
}) {
  routes
    ..addAuth('GET', '/api/v1/issues', (request, auth) {
      final query = request.url.queryParameters;
      final limit = parseBoundedIntQueryParam(
        query,
        'limit',
        defaultValue: IssueService.defaultIssuesPageLimit,
        min: 1,
        max: IssueService.maxIssuesPageLimit,
      );
      final offset = parseBoundedIntQueryParam(
        query,
        'offset',
        defaultValue: 0,
        min: 0,
      );
      final page = issueService.listIssues(
        viewer: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        statusRaw: query['status'],
        issueTypeRaw: query['issueType'],
        query: query['q'],
        limit: limit,
        offset: offset,
      );
      return jsonResponse(200, page);
    })
    ..addAuth('POST', '/api/v1/issues', (request, auth) async {
      final body = await readJsonObject(request);
      final created = await issueService.createIssue(
        reporter: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        payload: body,
      );
      return jsonResponse(201, created);
    })
    ..addAuth1('GET', '/api/v1/issues/<id>', (_, auth, id) {
      final issueId = parsePositiveIntParam(decodeRouteParam(id, 'id'), 'id');
      return jsonResponse(
        200,
        issueService.getIssue(
          viewer: auth.user,
          serverAllowAdult: auth.serverAllowAdult,
          issueId: issueId,
        ),
      );
    })
    ..addAuth1('POST', '/api/v1/issues/<id>/comments', (
      request,
      auth,
      id,
    ) async {
      final issueId = parsePositiveIntParam(decodeRouteParam(id, 'id'), 'id');
      final body = await readJsonObject(request);
      final created = await issueService.addComment(
        actor: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        issueId: issueId,
        payload: body,
      );
      return jsonResponse(201, created);
    })
    ..addAdmin1('POST', '/api/v1/issues/<id>/status', (
      request,
      auth,
      id,
    ) async {
      final issueId = parsePositiveIntParam(decodeRouteParam(id, 'id'), 'id');
      final body = await readJsonObject(request);
      final updated = await issueService.updateIssueStatus(
        admin: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        issueId: issueId,
        payload: body,
      );
      return jsonResponse(200, updated);
    })
    ..addAdmin1('DELETE', '/api/v1/issues/<id>', (_, auth, id) {
      final issueId = parsePositiveIntParam(decodeRouteParam(id, 'id'), 'id');
      issueService.deleteIssue(
        admin: auth.user,
        serverAllowAdult: auth.serverAllowAdult,
        issueId: issueId,
      );
      return noContentResponse();
    });
}
