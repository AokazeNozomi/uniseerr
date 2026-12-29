import 'package:uniseerr_core/uniseerr_core.dart';

import '../config/uniseerr_config.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'auth_service.dart';
import 'cover_store.dart';
import 'discover_service.dart';
import 'integration_service.dart';
import 'portal_serializers.dart';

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
    required this.redactor,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final UniseerrDatabase database;
  final UniseerrConfig config;
  final AuthService authService;
  final IntegrationService integrationService;
  final CoverStore coverStore;
  final DiscoverService discoverService;
  final SecretRedactor redactor;
  final DateTime Function() _clock;

  /// Returns serialized application settings without leaking write-only secrets.
  Map<String, Object?> getSettings() =>
      PortalSerializers.appSettings(database, config);

  /// Strictly validates all fields before atomically persisting global
  /// application settings in a single `IMMEDIATE` transaction.
  Map<String, Object?> updateSettings(Map<String, Object?> body) {
    final changes = <String, String?>{};
    final secretsToRegister = <String>[];
    var shouldInvalidateDiscoverCache = false;

    if (body.containsKey('allowAdultContent')) {
      final rawAllowAdult = body['allowAdultContent'];
      if (rawAllowAdult is! bool) {
        throw const ValidationError(
          'Field "allowAdultContent" must be a boolean.',
        );
      }
      changes['allowAdultContent'] = rawAllowAdult.toString();
      shouldInvalidateDiscoverCache = true;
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
      changes['enabledDomains'] = domains.join(',');
      shouldInvalidateDiscoverCache = true;
    }

    if (body.containsKey('defaultQuota')) {
      final rawQuota = body['defaultQuota'];
      if (rawQuota == null) {
        changes['defaultQuota'] = null;
      } else if (rawQuota is int) {
        if (rawQuota < 0) {
          throw const ValidationError('defaultQuota must be non-negative.');
        }
        changes['defaultQuota'] = '$rawQuota';
      } else {
        throw const ValidationError(
          'Field "defaultQuota" must be a non-negative integer or null.',
        );
      }
    }

    _stageWebhookSetting(
      payload: body,
      key: 'sfwWebhookUrl',
      clearKey: 'clearSfwWebhookUrl',
      validatePublicUrl: true,
      changes: changes,
      secretsToRegister: secretsToRegister,
    );
    _stageWebhookSetting(
      payload: body,
      key: 'adultWebhookUrl',
      clearKey: 'clearAdultWebhookUrl',
      validatePublicUrl: true,
      changes: changes,
      secretsToRegister: secretsToRegister,
    );
    _stageWebhookSetting(
      payload: body,
      key: 'webhookSecret',
      clearKey: 'clearWebhookSecret',
      validatePublicUrl: false,
      changes: changes,
      secretsToRegister: secretsToRegister,
    );

    database.settings.applyChanges(changes, now: _clock());
    for (final secret in secretsToRegister) {
      redactor.register(secret);
    }
    if (shouldInvalidateDiscoverCache) {
      discoverService.invalidateCache();
    }

    return PortalSerializers.appSettings(database, config);
  }

  /// Lists all configured service instances (redacted).
  List<Map<String, Object?>> listInstances() =>
      integrationService.listInstances();

  /// Creates a service instance and invalidates cached discovery results.
  Map<String, Object?> createInstance(Map<String, Object?> body) {
    final created = integrationService.createInstance(body);
    discoverService.invalidateCache();
    return PortalSerializers.serviceInstance(created);
  }

  /// Updates a service instance and invalidates discovery cache.
  /// Adult ratcheting (database rows + cover cache) is handled inside
  /// [IntegrationService.updateInstance].
  Map<String, Object?> updateInstance(
    String instanceId,
    Map<String, Object?> body,
  ) {
    final updated = integrationService.updateInstance(instanceId, body);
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

  /// Fetches live root folders, quality profiles, tags, and Scryer libraries
  /// for a configured `*arr` v3 or Scryer instance.
  Future<Map<String, Object?>> getInstanceOptions(String instanceId) =>
      integrationService.getInstanceOptions(instanceId);

  /// Lists all users with their rolling quota usage.
  List<Map<String, Object?>> listUsers() {
    final defaultQuota = PortalSerializers.readDefaultQuota(database);
    return database.users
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
    final existing = database.users.getUserById(userId);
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

    final updated = database.users.updateUser(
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
      now: _clock(),
    );

    if (existing.isActive && !updated.isActive) {
      database.auth.deleteSessionsForUser(userId);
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

  void _stageWebhookSetting({
    required Map<String, Object?> payload,
    required String key,
    required String clearKey,
    required bool validatePublicUrl,
    required Map<String, String?> changes,
    required List<String> secretsToRegister,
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
      changes[key] = null;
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
    secretsToRegister.add(trimmed);
    changes[key] = trimmed;
  }
}
