import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_core/uniseerr_core.dart';

import '../services/auth_service.dart';
import '../services/portal_serializers.dart';
import '../services/user_provider_service.dart';
import 'route_registry.dart';

/// Registers per-user provider session sync/revocation and purchase library routes.
void registerAccountRoutes(
  RouteRegistry routes, {
  required AuthService authService,
  required UserProviderService providerService,
}) {
  routes.get('/api/v1/users/me/providers', (shelf.Request request) async {
    authService.requireAuth(request);
    final stores = await ProviderExtension.stores();
    return jsonResponse({
      'items': [
        for (final entry in stores.entries)
          {
            'id': entry.key,
            'name': entry.value['name'],
            if (entry.value['fulfillmentUnavailable'] case final String reason)
              'fulfillmentUnavailable': reason,
            'capabilities': entry.value['capabilities'],
            if (entry.value['localSession'] == true) 'localSession': true,
            if (entry.value['sessionProtocol'] == 'verified-v1')
              'verifiedSync': true,
            if (entry.value['accountUnavailable'] case final String reason)
              'accountUnavailable': reason
            else if (entry.value['loginOrigin'] case final String origin)
              'loginOrigin': origin,
          },
      ],
    });
  });
  routes.post('/api/v1/users/me/providers/<providerId>/login', (
    shelf.Request request,
    String providerId,
  ) async {
    final auth = authService.requireInteractiveAuth(
      request,
      message: 'Provider sign-in requires an interactive browser session.',
    );
    final body = await readJsonObject(request, maxBytes: 16384);
    return jsonResponse(
      await providerService.signIn(
        auth.user.id,
        providerId,
        body,
        allowAdult: auth.effectiveAllowAdult,
      ),
    );
  });
  routes.get('/api/v1/users/me/providers/<providerId>/session', (
    shelf.Request request,
    String providerId,
  ) async {
    final auth = authService.requireAuth(request);
    final status = await providerService.getSessionStatus(
      auth.user.id,
      providerId,
      allowAdult: auth.effectiveAllowAdult,
    );
    return jsonResponse(status);
  });

  routes.put('/api/v1/users/me/providers/<providerId>/session', (
    shelf.Request request,
    String providerId,
  ) async {
    final auth = authService.requireAuth(request);
    final body = await readJsonObject(request, maxBytes: 512 * 1024);
    final isSync = body.length == 1 && body['sync'] == true;
    final downloadInstanceId = body['downloadInstanceId'];
    final isDownloadToggle =
        downloadInstanceId is String &&
        downloadInstanceId.trim().isNotEmpty &&
        body.keys.every(
          (key) => key == 'downloadInstanceId' || key == 'downloads',
        ) &&
        (!body.containsKey('downloads') || body['downloads'] is bool);
    if (isSync || isDownloadToggle) {
      authService.requireInteractiveAuth(
        request,
        message:
            'Provider session sync requires an interactive browser session.',
      );
      return jsonResponse(
        await providerService.syncVerified(
          auth.user.id,
          providerId,
          downloadInstanceId: isDownloadToggle
              ? (downloadInstanceId).trim()
              : null,
          allowDownloads: body['downloads'] as bool?,
          allowAdult: auth.effectiveAllowAdult,
        ),
      );
    }
    final rawCookie = PortalSerializers.requireString(body, 'cookie');
    final status = await providerService.saveAndSyncSession(
      userId: auth.user.id,
      providerId: providerId,
      rawCookieInput: rawCookie,
      allowAdult: auth.effectiveAllowAdult,
    );
    return jsonResponse(status);
  });

  routes.delete('/api/v1/users/me/providers/<providerId>/session', (
    shelf.Request request,
    String providerId,
  ) async {
    final auth = authService.requireAuth(request);
    await providerService.clearAndRevokeSession(auth.user.id, providerId);
    return noContentResponse();
  });

  routes.get('/api/v1/users/me/providers/<providerId>/purchases', (
    shelf.Request request,
    String providerId,
  ) async {
    final auth = authService.requireAuth(request);
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      authService.database,
      authService.config,
    );
    final items = await providerService.listPurchasedWorks(
      userId: auth.user.id,
      providerId: providerId,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: auth.user.allowAdult,
      query: request.url.queryParameters['query'],
    );
    return jsonResponse(<String, Object?>{'items': items});
  });
}
