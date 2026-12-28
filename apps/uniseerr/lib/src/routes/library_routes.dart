import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/media_identity.dart';
import '../services/auth_service.dart';
import '../services/library_sync_service.dart';
import '../services/portal_serializers.dart';
import 'route_registry.dart';

/// Registers unified library sync, capability-gated fulfillment actions, and
/// sandboxed extras proxy routes.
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

  routes.post(
    '/api/v1/library/<mediaType>/<providerId>/<externalId>/actions/<action>',
    (
      shelf.Request request,
      String mediaType,
      String providerId,
      String externalId,
      String action,
    ) async {
      final auth = authService.requireAuth(
        authRequestContextFromShelf(request),
      );
      final parameters = await readJsonObject(request);
      final mediaId = _parseMediaIdParams(mediaType, providerId, externalId);
      final result = await librarySyncService.runAction(
        mediaId: mediaId,
        action: decodePathParam(action, 'action'),
        parameters: parameters,
        serverAllowAdult: auth.serverAllowAdult,
        userAllowAdult: auth.user.allowAdult,
      );
      return jsonResponse(result);
    },
  );

  routes.get(
    '/api/v1/library/<mediaType>/<providerId>/<externalId>/extras/file',
    (
      shelf.Request request,
      String mediaType,
      String providerId,
      String externalId,
    ) => _handleFetchExtraFile(
      request,
      parseMediaId: () =>
          _parseMediaIdParams(mediaType, providerId, externalId),
      authService: authService,
      librarySyncService: librarySyncService,
    ),
  );

  routes.get(
    '/api/v1/library/<mediaType>/<providerId>/<externalId>/extras',
    (
      shelf.Request request,
      String mediaType,
      String providerId,
      String externalId,
    ) => _handleListExtras(
      request,
      parseMediaId: () =>
          _parseMediaIdParams(mediaType, providerId, externalId),
      authService: authService,
      librarySyncService: librarySyncService,
    ),
  );

  routes.post('/api/v1/library/<itemKey>/hydrate', (
    shelf.Request request,
    String itemKey,
  ) {
    return _handleCompositeAction(
      request,
      itemKey: itemKey,
      action: 'hydrate',
      authService: authService,
      librarySyncService: librarySyncService,
    );
  });

  routes.post('/api/v1/library/<itemKey>/subtitles', (
    shelf.Request request,
    String itemKey,
  ) {
    return _handleCompositeAction(
      request,
      itemKey: itemKey,
      action: 'subtitles',
      authService: authService,
      librarySyncService: librarySyncService,
    );
  });

  routes.post('/api/v1/library/<itemKey>/lrc', (
    shelf.Request request,
    String itemKey,
  ) {
    return _handleCompositeAction(
      request,
      itemKey: itemKey,
      action: 'lrc',
      authService: authService,
      librarySyncService: librarySyncService,
    );
  });

  routes.get(
    '/api/v1/library/<itemKey>/extras/file',
    (shelf.Request request, String itemKey) => _handleFetchExtraFile(
      request,
      parseMediaId: () => LibrarySyncService.parseCompositeKey(itemKey),
      authService: authService,
      librarySyncService: librarySyncService,
    ),
  );

  routes.get(
    '/api/v1/library/<itemKey>/extras',
    (shelf.Request request, String itemKey) => _handleListExtras(
      request,
      parseMediaId: () => LibrarySyncService.parseCompositeKey(itemKey),
      authService: authService,
      librarySyncService: librarySyncService,
    ),
  );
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

CanonicalMediaId _parseMediaIdParams(
  String mediaType,
  String providerId,
  String externalId,
) => CanonicalMediaId(
  mediaType: PortalSerializers.parseMediaType(
    decodePathParam(mediaType, 'mediaType'),
  ),
  providerId: decodePathParam(providerId, 'providerId'),
  externalId: decodePathParam(externalId, 'externalId'),
);

Future<shelf.Response> _handleListExtras(
  shelf.Request request, {
  required CanonicalMediaId Function() parseMediaId,
  required AuthService authService,
  required LibrarySyncService librarySyncService,
}) async {
  final auth = authService.requireAuth(authRequestContextFromShelf(request));
  final items = await librarySyncService.listExtras(
    mediaId: parseMediaId(),
    serverAllowAdult: auth.serverAllowAdult,
    userAllowAdult: auth.user.allowAdult,
  );
  return jsonResponse(<String, Object?>{'items': items});
}

Future<shelf.Response> _handleFetchExtraFile(
  shelf.Request request, {
  required CanonicalMediaId Function() parseMediaId,
  required AuthService authService,
  required LibrarySyncService librarySyncService,
}) async {
  final auth = authService.requireAuth(authRequestContextFromShelf(request));
  final assetId =
      request.url.queryParameters['id'] ??
      request.url.queryParameters['asset'] ??
      '';
  if (assetId.isEmpty) {
    throw const ValidationError('Query parameter "id" is required.');
  }
  final asset = await librarySyncService.fetchExtraFile(
    mediaId: parseMediaId(),
    assetId: assetId,
    serverAllowAdult: auth.serverAllowAdult,
    userAllowAdult: auth.user.allowAdult,
  );
  return _extraFileResponse(asset);
}

Future<shelf.Response> _handleCompositeAction(
  shelf.Request request, {
  required String itemKey,
  required String action,
  required AuthService authService,
  required LibrarySyncService librarySyncService,
}) async {
  final auth = authService.requireAuth(authRequestContextFromShelf(request));
  final parameters = await readJsonObject(request);
  final mediaId = LibrarySyncService.parseCompositeKey(itemKey);
  final result = await librarySyncService.runAction(
    mediaId: mediaId,
    action: action,
    parameters: parameters,
    serverAllowAdult: auth.serverAllowAdult,
    userAllowAdult: auth.user.allowAdult,
  );
  return jsonResponse(result);
}

shelf.Response _extraFileResponse(ProxiedExtraAsset asset) {
  final disposition = asset.inline
      ? 'inline; filename="${asset.filename}"'
      : 'attachment; filename="${asset.filename}"';
  return shelf.Response.ok(
    asset.bytes,
    headers: <String, Object>{
      'content-type': asset.contentType,
      'content-disposition': disposition,
      'x-content-type-options': 'nosniff',
      'content-security-policy': sandboxAssetContentSecurityPolicy,
      'cache-control': 'private, no-store',
    },
  );
}
