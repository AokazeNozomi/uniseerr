import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/media_identity.dart';
import '../services/auth_service.dart';
import '../services/cover_store.dart';
import '../services/discover_service.dart';
import '../services/integration_service.dart';
import '../services/portal_serializers.dart';
import '../services/watch_rule_service.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'route_registry.dart';

/// Registers administrator routes for global settings, service instances, and
/// user permissions/quotas.
void registerAdminRoutes(
  RouteRegistry routes, {
  required AuthService authService,
  required IntegrationService integrationService,
  required CoverStore coverStore,
  required DiscoverService discoverService,
  required WatchRuleService watchRuleService,
  required SecretRedactor redactor,
}) {
  routes.get('/api/v1/settings', (shelf.Request request) {
    authService.requireAdmin(request);
    return jsonResponse(
      PortalSerializers.appSettings(authService.database, authService.config),
    );
  });

  routes.patch('/api/v1/settings', (shelf.Request request) async {
    authService.requireAdmin(request);
    final body = await readJsonObject(request);
    final database = authService.database;
    final previousAllowAdult = PortalSerializers.readServerAllowAdult(
      database,
      authService.config,
    );

    if (body['allowAdultContent'] is bool) {
      final nextAllowAdult = body['allowAdultContent'] as bool;
      database.setSetting('allowAdultContent', nextAllowAdult.toString());
      if (previousAllowAdult && !nextAllowAdult) {
        watchRuleService.pauseAllAdultRules();
      }
      discoverService.invalidateCache();
    }

    if (body['enabledDomains'] is List) {
      final domains = <String>[];
      for (final raw in body['enabledDomains'] as List) {
        if (raw is String) {
          domains.add(PortalSerializers.parseMediaType(raw).wireValue);
        }
      }
      database.setSetting('enabledDomains', domains.join(','));
      discoverService.invalidateCache();
    }

    if (body.containsKey('defaultQuota') && body['defaultQuota'] == null) {
      database.deleteSetting('defaultQuota');
    } else if (body['defaultQuota'] is int) {
      final quota = body['defaultQuota'] as int;
      if (quota < 0) {
        throw const ValidationError('defaultQuota must be non-negative.');
      }
      database.setSetting('defaultQuota', '$quota');
    }

    _updateWebhookSetting(
      database: database,
      redactor: redactor,
      payload: body,
      key: 'sfwWebhookUrl',
      clearKey: 'clearSfwWebhookUrl',
      validatePublicUrl: true,
    );
    _updateWebhookSetting(
      database: database,
      redactor: redactor,
      payload: body,
      key: 'adultWebhookUrl',
      clearKey: 'clearAdultWebhookUrl',
      validatePublicUrl: true,
    );
    _updateWebhookSetting(
      database: database,
      redactor: redactor,
      payload: body,
      key: 'webhookSecret',
      clearKey: 'clearWebhookSecret',
      validatePublicUrl: false,
    );

    return jsonResponse(
      PortalSerializers.appSettings(database, authService.config),
    );
  });

  routes.get('/api/v1/instances', (shelf.Request request) {
    authService.requireAdmin(request);
    return jsonResponse(<String, Object?>{
      'items': integrationService.listInstances(),
    });
  });

  routes.get('/api/v1/instances/capabilities', (shelf.Request request) async {
    authService.requireAdmin(request);
    final summary = await integrationService.getCapabilitiesSummary();
    return jsonResponse(summary);
  });

  routes.post('/api/v1/instances', (shelf.Request request) async {
    authService.requireAdmin(request);
    final body = await readJsonObject(request);
    final created = integrationService.createInstance(body);
    discoverService.invalidateCache();
    return jsonResponse(
      PortalSerializers.serviceInstance(created),
      statusCode: 201,
    );
  });

  routes.patch('/api/v1/instances/<id>', (
    shelf.Request request,
    String id,
  ) async {
    authService.requireAdmin(request);
    final body = await readJsonObject(request);
    final previous = authService.database.getInstanceById(id);
    final updated = integrationService.updateInstance(id, body);
    if (previous != null && !previous.isAdult && updated.isAdult) {
      coverStore.ratchetInstanceAdult(id);
    }
    discoverService.invalidateCache();
    return jsonResponse(PortalSerializers.serviceInstance(updated));
  });

  routes.delete('/api/v1/instances/<id>', (shelf.Request request, String id) {
    authService.requireAdmin(request);
    integrationService.deleteInstance(id);
    discoverService.invalidateCache();
    return noContentResponse();
  });

  routes.post('/api/v1/instances/<id>/test', (
    shelf.Request request,
    String id,
  ) async {
    authService.requireAdmin(request);
    final result = await integrationService.testConnection(id);
    return jsonResponse(result);
  });

  routes.get('/api/v1/users', (shelf.Request request) {
    authService.requireAdmin(request);
    final defaultQuota = PortalSerializers.readDefaultQuota(
      authService.database,
    );
    final items = authService.database
        .listUsers()
        .map(
          (user) => PortalSerializers.userProfile(
            user,
            quotaUsed: authService.countUserQuotaUsed(user),
            defaultQuota: defaultQuota,
          ),
        )
        .toList(growable: false);
    return jsonResponse(<String, Object?>{'items': items});
  });

  routes.patch('/api/v1/users/<id>', (shelf.Request request, String id) async {
    final admin = authService.requireAdmin(request);
    final userId = parsePositiveIntParam(id, 'id');
    final body = await readJsonObject(request);
    final existing = authService.database.getUserById(userId);
    if (existing == null) {
      throw NotFoundError('User $userId was not found.');
    }

    final nextRole = body['role'] is String
        ? PortalSerializers.parseUserRole(body['role'] as String)
        : null;
    final nextEnabled = body['enabled'] is bool
        ? body['enabled'] as bool
        : (body['isActive'] is bool ? body['isActive'] as bool : null);
    if (existing.id == admin.user.id &&
        (nextRole == UserRole.user || nextEnabled == false)) {
      throw const ConflictError(
        'Administrators cannot demote or disable their own account.',
      );
    }

    final clearQuotaLimit =
        body.containsKey('quotaLimit') && body['quotaLimit'] == null;
    if (body.containsKey('quotaLimit') &&
        body['quotaLimit'] != null &&
        body['quotaLimit'] is! int) {
      throw const ValidationError(
        'Field "quotaLimit" must be an integer or null.',
      );
    }
    final nextAllowAdult = body['allowAdult'] is bool
        ? body['allowAdult'] as bool
        : null;
    final nextEmail = body.containsKey('email')
        ? PortalSerializers.optionalString(body, 'email')
        : null;
    final clearEmail = body.containsKey('email') && nextEmail == null;
    final updated = authService.database.updateUser(
      userId,
      displayName: body.containsKey('displayName')
          ? PortalSerializers.optionalString(body, 'displayName')
          : null,
      email: nextEmail,
      clearEmail: clearEmail,
      role: nextRole,
      allowAdult: nextAllowAdult,
      autoApprove: body['autoApprove'] is bool
          ? body['autoApprove'] as bool
          : null,
      quotaLimit: body['quotaLimit'] is int ? body['quotaLimit'] as int : null,
      clearQuotaLimit: clearQuotaLimit,
      quotaWindowDays: body['quotaWindowDays'] is int
          ? body['quotaWindowDays'] as int
          : null,
      isActive: nextEnabled,
    );

    if (existing.isActive && !updated.isActive) {
      authService.database.deleteSessionsForUser(userId);
    }
    if (existing.allowAdult && !updated.allowAdult) {
      discoverService.invalidateCache();
    }

    final defaultQuota = PortalSerializers.readDefaultQuota(
      authService.database,
    );
    return jsonResponse(
      PortalSerializers.userProfile(
        updated,
        quotaUsed: authService.countUserQuotaUsed(updated),
        defaultQuota: defaultQuota,
      ),
    );
  });
}

void _updateWebhookSetting({
  required UniseerrDatabase database,
  required SecretRedactor redactor,
  required Map<String, Object?> payload,
  required String key,
  required String clearKey,
  required bool validatePublicUrl,
}) {
  if (payload[clearKey] == true) {
    database.deleteSetting(key);
    return;
  }
  final rawValue = payload[key];
  if (rawValue is! String || rawValue.trim().isEmpty) {
    return;
  }
  final trimmed = rawValue.trim();
  if (validatePublicUrl && validateStrictPublicHttpUrl(trimmed) == null) {
    throw ValidationError(
      'Field "$key" must be a strict public HTTP or HTTPS URL.',
    );
  }
  redactor.register(trimmed);
  database.setSetting(key, trimmed);
}
