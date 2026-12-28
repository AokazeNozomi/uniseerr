import 'package:uniseerr_core/uniseerr_core.dart';

import '../config/uniseerr_config.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'auth_service.dart';
import 'cover_store.dart';
import 'discover_service.dart';
import 'integration_service.dart';
import 'portal_serializers.dart';
import 'watch_rule_service.dart';

/// Coordinates administrator operations across settings, service instances,
/// user permissions/quotas, cover-cache ratcheting, and discovery cache
/// invalidation so HTTP routes never touch storage directly.
class AdminService {
  AdminService({
    required this.database,
    required this.config,
    required this.authService,
    required this.integrationService,
    required this.coverStore,
    required this.discoverService,
    required this.watchRuleService,
    required this.redactor,
  });

  final UniseerrDatabase database;
  final UniseerrConfig config;
  final AuthService authService;
  final IntegrationService integrationService;
  final CoverStore coverStore;
  final DiscoverService discoverService;
  final WatchRuleService watchRuleService;
  final SecretRedactor redactor;

  /// Returns serialized application settings without leaking write-only secrets.
  Map<String, Object?> getSettings() =>
      PortalSerializers.appSettings(database, config);

  /// Strictly validates and persists global application settings.
  Map<String, Object?> updateSettings(Map<String, Object?> body) {
    final previousAllowAdult = PortalSerializers.readServerAllowAdult(
      database,
      config,
    );

    if (body.containsKey('allowAdultContent')) {
      final rawAllowAdult = body['allowAdultContent'];
      if (rawAllowAdult is! bool) {
        throw const ValidationError(
          'Field "allowAdultContent" must be a boolean.',
        );
      }
      database.setSetting('allowAdultContent', rawAllowAdult.toString());
      if (previousAllowAdult && !rawAllowAdult) {
        watchRuleService.pauseAllAdultRules();
      }
      discoverService.invalidateCache();
    }

    if (body.containsKey('enabledDomains')) {
      final rawDomains = body['enabledDomains'];
      if (rawDomains is! List) {
        throw const ValidationError(
          'Field "enabledDomains" must be an array of media domain strings.',
        );
      }
      final domains = <String>[];
      for (final raw in rawDomains) {
        if (raw is! String) {
          throw const ValidationError(
            'Field "enabledDomains" entries must be strings.',
          );
        }
        domains.add(PortalSerializers.parseMediaType(raw).wireValue);
      }
      database.setSetting('enabledDomains', domains.join(','));
      discoverService.invalidateCache();
    }

    if (body.containsKey('defaultQuota')) {
      final rawQuota = body['defaultQuota'];
      if (rawQuota == null) {
        database.deleteSetting('defaultQuota');
      } else if (rawQuota is int) {
        if (rawQuota < 0) {
          throw const ValidationError('defaultQuota must be non-negative.');
        }
        database.setSetting('defaultQuota', '$rawQuota');
      } else {
        throw const ValidationError(
          'Field "defaultQuota" must be a non-negative integer or null.',
        );
      }
    }

    _updateWebhookSetting(
      payload: body,
      key: 'sfwWebhookUrl',
      clearKey: 'clearSfwWebhookUrl',
      validatePublicUrl: true,
    );
    _updateWebhookSetting(
      payload: body,
      key: 'adultWebhookUrl',
      clearKey: 'clearAdultWebhookUrl',
      validatePublicUrl: true,
    );
    _updateWebhookSetting(
      payload: body,
      key: 'webhookSecret',
      clearKey: 'clearWebhookSecret',
      validatePublicUrl: false,
    );

    return PortalSerializers.appSettings(database, config);
  }

  /// Lists all configured service instances (redacted).
  List<Map<String, Object?>> listInstances() =>
      integrationService.listInstances();

  /// Summarizes enabled service capabilities.
  Future<Map<String, Object?>> getCapabilitiesSummary() =>
      integrationService.getCapabilitiesSummary();

  /// Creates a service instance and invalidates cached discovery results.
  Map<String, Object?> createInstance(Map<String, Object?> body) {
    final created = integrationService.createInstance(body);
    discoverService.invalidateCache();
    return PortalSerializers.serviceInstance(created);
  }

  /// Updates a service instance and atomically ratchets cover cache entries
  /// and invalidates discovery cache when adult classification escalates.
  Map<String, Object?> updateInstance(
    String instanceId,
    Map<String, Object?> body,
  ) {
    final previous = database.getInstanceById(instanceId);
    final updated = integrationService.updateInstance(instanceId, body);
    if (previous != null && !previous.isAdult && updated.isAdult) {
      coverStore.ratchetInstanceAdult(instanceId);
    }
    discoverService.invalidateCache();
    return PortalSerializers.serviceInstance(updated);
  }

  /// Deletes a service instance and invalidates cached discovery results.
  void deleteInstance(String instanceId) {
    integrationService.deleteInstance(instanceId);
    discoverService.invalidateCache();
  }

  /// Tests connectivity to a configured service instance.
  Future<Map<String, Object?>> testInstanceConnection(String instanceId) =>
      integrationService.testConnection(instanceId);

  /// Lists all users with their rolling quota usage.
  List<Map<String, Object?>> listUsers() {
    final defaultQuota = PortalSerializers.readDefaultQuota(database);
    return database
        .listUsers()
        .map(
          (user) => PortalSerializers.userProfile(
            user,
            quotaUsed: authService.countUserQuotaUsed(user),
            defaultQuota: defaultQuota,
          ),
        )
        .toList(growable: false);
  }

  /// Strictly validates and updates a user account's permissions and quotas.
  Map<String, Object?> updateUser({
    required UserRecord admin,
    required int userId,
    required Map<String, Object?> body,
  }) {
    final existing = database.getUserById(userId);
    if (existing == null) {
      throw NotFoundError('User $userId was not found.');
    }

    String? nextDisplayName;
    if (body.containsKey('displayName')) {
      nextDisplayName = PortalSerializers.requireString(body, 'displayName');
    }

    String? nextEmail;
    var clearEmail = false;
    if (body.containsKey('email')) {
      final rawEmail = body['email'];
      if (rawEmail == null) {
        clearEmail = true;
      } else if (rawEmail is String) {
        final trimmed = rawEmail.trim();
        if (trimmed.isEmpty) {
          clearEmail = true;
        } else {
          nextEmail = trimmed;
        }
      } else {
        throw const ValidationError('Field "email" must be a string or null.');
      }
    }

    UserRole? nextRole;
    if (body.containsKey('role')) {
      final rawRole = body['role'];
      if (rawRole is! String) {
        throw const ValidationError('Field "role" must be a string.');
      }
      nextRole = PortalSerializers.parseUserRole(rawRole);
    }

    bool? nextEnabled;
    if (body.containsKey('enabled')) {
      final rawEnabled = body['enabled'];
      if (rawEnabled is! bool) {
        throw const ValidationError('Field "enabled" must be a boolean.');
      }
      nextEnabled = rawEnabled;
    } else if (body.containsKey('isActive')) {
      final rawIsActive = body['isActive'];
      if (rawIsActive is! bool) {
        throw const ValidationError('Field "isActive" must be a boolean.');
      }
      nextEnabled = rawIsActive;
    }

    if (existing.id == admin.id &&
        (nextRole == UserRole.user || nextEnabled == false)) {
      throw const ConflictError(
        'Administrators cannot demote or disable their own account.',
      );
    }

    bool? nextAllowAdult;
    if (body.containsKey('allowAdult')) {
      final rawAllowAdult = body['allowAdult'];
      if (rawAllowAdult is! bool) {
        throw const ValidationError('Field "allowAdult" must be a boolean.');
      }
      nextAllowAdult = rawAllowAdult;
    }

    bool? nextAutoApprove;
    if (body.containsKey('autoApprove')) {
      final rawAutoApprove = body['autoApprove'];
      if (rawAutoApprove is! bool) {
        throw const ValidationError('Field "autoApprove" must be a boolean.');
      }
      nextAutoApprove = rawAutoApprove;
    }

    int? nextQuotaLimit;
    var clearQuotaLimit = false;
    if (body.containsKey('quotaLimit')) {
      final rawQuotaLimit = body['quotaLimit'];
      if (rawQuotaLimit == null) {
        clearQuotaLimit = true;
      } else if (rawQuotaLimit is int) {
        if (rawQuotaLimit < 0) {
          throw const ValidationError(
            'Field "quotaLimit" must be non-negative.',
          );
        }
        nextQuotaLimit = rawQuotaLimit;
      } else {
        throw const ValidationError(
          'Field "quotaLimit" must be an integer or null.',
        );
      }
    }

    int? nextQuotaWindowDays;
    if (body.containsKey('quotaWindowDays')) {
      final rawWindow = body['quotaWindowDays'];
      if (rawWindow is! int || rawWindow < 1) {
        throw const ValidationError(
          'Field "quotaWindowDays" must be an integer >= 1.',
        );
      }
      nextQuotaWindowDays = rawWindow;
    }

    final updated = database.updateUser(
      userId,
      displayName: nextDisplayName,
      email: nextEmail,
      clearEmail: clearEmail,
      role: nextRole,
      allowAdult: nextAllowAdult,
      autoApprove: nextAutoApprove,
      quotaLimit: nextQuotaLimit,
      clearQuotaLimit: clearQuotaLimit,
      quotaWindowDays: nextQuotaWindowDays,
      isActive: nextEnabled,
    );

    if (existing.isActive && !updated.isActive) {
      database.deleteSessionsForUser(userId);
    }
    if (existing.allowAdult && !updated.allowAdult) {
      discoverService.invalidateCache();
    }

    final defaultQuota = PortalSerializers.readDefaultQuota(database);
    return PortalSerializers.userProfile(
      updated,
      quotaUsed: authService.countUserQuotaUsed(updated),
      defaultQuota: defaultQuota,
    );
  }

  void _updateWebhookSetting({
    required Map<String, Object?> payload,
    required String key,
    required String clearKey,
    required bool validatePublicUrl,
  }) {
    if (payload.containsKey(clearKey) && payload[clearKey] is! bool) {
      throw ValidationError('Field "$clearKey" must be a boolean.');
    }
    if (payload[clearKey] == true) {
      if (payload.containsKey(key) &&
          payload[key] != null &&
          (payload[key] is! String ||
              (payload[key] as String).trim().isNotEmpty)) {
        throw ValidationError(
          'Cannot simultaneously supply "$key" and "$clearKey".',
        );
      }
      database.deleteSetting(key);
      return;
    }
    if (!payload.containsKey(key)) {
      return;
    }
    final rawValue = payload[key];
    if (rawValue is! String) {
      throw ValidationError(
        'Field "$key" must be a non-empty string or use "$clearKey": true.',
      );
    }
    final trimmed = rawValue.trim();
    if (trimmed.isEmpty) {
      throw ValidationError(
        'Field "$key" must not be blank; use "$clearKey": true to clear it.',
      );
    }
    if (validatePublicUrl && validateStrictPublicHttpUrl(trimmed) == null) {
      throw ValidationError(
        'Field "$key" must be a strict public HTTP or HTTPS URL.',
      );
    }
    redactor.register(trimmed);
    database.setSetting(key, trimmed);
  }
}
