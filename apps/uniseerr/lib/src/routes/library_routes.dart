import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_core/uniseerr_core.dart';

import '../services/auth_service.dart';
import '../services/library_sync_service.dart';
import '../services/portal_serializers.dart';
import 'route_registry.dart';

/// Registers read-only Media Server library availability and admin sync routes.
void registerLibraryRoutes(
  RouteRegistry routes, {
  required AuthService authService,
  required LibrarySyncService librarySyncService,
}) {
  routes.get('/api/v1/library', (shelf.Request request) {
    final auth = authService.requireAuth(authRequestContextFromShelf(request));
    final query = request.url.queryParameters;
    final rawMediaType = query['mediaType']?.trim();
    final mediaType = rawMediaType != null && rawMediaType.isNotEmpty
        ? PortalSerializers.parseMediaType(rawMediaType)
        : null;
    final limit = _parseBoundedIntQueryParam(
      query,
      'limit',
      defaultValue: LibrarySyncService.defaultLibraryPageLimit,
      min: 1,
      max: LibrarySyncService.maxLibraryPageLimit,
    );
    final offset = _parseBoundedIntQueryParam(
      query,
      'offset',
      defaultValue: 0,
      min: 0,
    );
    final page = librarySyncService.listLibrary(
      serverAllowAdult: auth.serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
      mediaType: mediaType,
      instanceId: query['instanceId'],
      query: query['q'],
      sort: query['sort'] ?? 'recent',
      limit: limit,
      offset: offset,
    );
    return jsonResponse(page);
  });

  routes.post('/api/v1/library/sync', (shelf.Request request) async {
    authService.requireAdmin(authRequestContextFromShelf(request));
    final summary = await librarySyncService.syncAll();
    return jsonResponse(summary);
  });
}

final RegExp _strictNonNegativeIntPattern = RegExp(r'^\d+$');

int _parseBoundedIntQueryParam(
  Map<String, String> query,
  String name, {
  required int defaultValue,
  required int min,
  int? max,
}) {
  final raw = query[name];
  if (raw == null || raw.isEmpty) {
    return defaultValue;
  }
  final parsed = _strictNonNegativeIntPattern.hasMatch(raw)
      ? int.tryParse(raw)
      : null;
  if (parsed == null || parsed < min || (max != null && parsed > max)) {
    final range = max != null ? 'between $min and $max' : '>= $min';
    throw ValidationError('Query parameter "$name" must be an integer $range.');
  }
  return parsed;
}
