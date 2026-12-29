import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:uniseerr_providers/uniseerr_providers.dart';

import '../config/uniseerr_config.dart';
import '../storage/metadata_extension_repository.dart';
import '../storage/uniseerr_database.dart';
import 'portal_serializers.dart';

/// Handles per-extension schema-validated settings, secret redaction,
/// upgrade-safe credential preservation, and declared account login/logout
/// flows for metadata extensions.
final class MetadataExtensionSettingsService {
  MetadataExtensionSettingsService({
    required this.database,
    required this.config,
    required this.pool,
    required this.redactor,
    required this.ensureSeeded,
    required this.runSerialized,
    required this.requireInstalled,
    required this.getHost,
    required this.safeErrorSummary,
    required this.clock,
    required this.notifyChanged,
  });

  static const int _minCookieSecretLength = 8;
  static const String redactedSettingPlaceholder = '[REDACTED]';

  final UniseerrDatabase database;
  final UniseerrConfig config;
  final ProviderPool pool;
  final SecretRedactor redactor;
  final Future<void> Function() ensureSeeded;
  final Future<T> Function<T>(String key, Future<T> Function() action)
  runSerialized;
  final MetadataExtensionRecord Function(String id) requireInstalled;
  final Future<MetadataExtensionHost> Function(String id) getHost;
  final String Function(String raw) safeErrorSummary;
  final DateTime Function() clock;
  final void Function() notifyChanged;

  /// Registers every stored secret setting across installed extensions with
  /// [redactor] on startup.
  void registerAllStoredSecrets() {
    for (final record in database.metadataExtensions.listInstalled()) {
      final manifest = tryParseManifest(record);
      if (manifest == null) {
        continue;
      }
      for (final field in manifest.settings) {
        if (!field.secret && field.inject == null) {
          continue;
        }
        final value = record.settings[field.key];
        if (value is String && value.isNotEmpty) {
          if (field.inject?.kind == 'cookie_header') {
            redactor.register(value);
            try {
              final pairs = parseCookieHeaderPairs(value);
              for (final pairValue in pairs.values) {
                if (pairValue.length >= _minCookieSecretLength) {
                  redactor.register(pairValue);
                }
              }
            } on ValidationError {
              // Ignore malformed legacy stored cookie headers during startup.
            }
          } else {
            redactor.register(value);
          }
        }
      }
    }
  }

  /// Returns redacted per-extension settings metadata for [extensionId].
  Future<Map<String, Object?>> getExtensionSettings(
    String extensionId, {
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    final normalizedId = PortalSerializers.validateSafeId(
      extensionId,
      label: 'extension id',
    );
    final record = requireInstalled(normalizedId);
    requireAdultPolicyAllowed(
      allowAdult: allowAdult,
      contentRating: record.contentRating,
    );
    final manifest = tryParseManifest(record);
    return <String, Object?>{
      'extensionId': record.id,
      'fields': serializeRedactedSettingFields(record, manifest),
    };
  }

  /// Validates and persists setting updates against `manifest.settings`,
  /// registers secret values with [redactor], evicts [extensionId] from [pool],
  /// and returns redacted settings.
  Future<Map<String, Object?>> updateExtensionSettings(
    String extensionId,
    Map<String, Object?> rawBody, {
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    final normalizedId = PortalSerializers.validateSafeId(
      extensionId,
      label: 'extension id',
    );
    return runSerialized(normalizedId, () async {
      final record = requireInstalled(normalizedId);
      requireAdultPolicyAllowed(
        allowAdult: allowAdult,
        contentRating: record.contentRating,
      );
      final manifest = parseManifest(record);
      final updates =
          rawBody.length == 1 &&
              rawBody.containsKey('settings') &&
              rawBody['settings'] is Map
          ? Map<String, Object?>.from(rawBody['settings'] as Map)
          : rawBody;
      final fieldsByKey = <String, MetadataSettingField>{
        for (final field in manifest.settings) field.key: field,
      };
      final nextSettings = Map<String, Object?>.from(record.settings);
      for (final entry in updates.entries) {
        final field = fieldsByKey[entry.key];
        if (field == null) {
          throw ValidationError(
            'Unknown setting "${entry.key}" for extension "$normalizedId".',
          );
        }
        final isSensitive = field.secret || field.inject != null;
        final rawValue = entry.value;
        if (rawValue == null) {
          nextSettings.remove(field.key);
          continue;
        }
        if (isSensitive) {
          if (rawValue is! String) {
            throw ValidationError(
              'Secret setting "${field.key}" must be a string or null.',
            );
          }
          if (rawValue == redactedSettingPlaceholder) {
            continue;
          }
          if (rawValue.isEmpty) {
            nextSettings.remove(field.key);
            continue;
          }
          if (field.inject != null &&
              field.inject!.kind != 'query' &&
              containsControlCharacters(rawValue)) {
            throw ValidationError(
              'Setting "${field.key}" contains invalid control characters.',
            );
          }
          if (field.inject?.kind == 'cookie_header') {
            _registerCookieHeaderSecrets(rawValue);
          } else {
            redactor.register(rawValue);
          }
          nextSettings[field.key] = rawValue;
          continue;
        }
        switch (field.type) {
          case 'boolean':
            if (rawValue is! bool) {
              throw ValidationError(
                'Setting "${field.key}" must be a boolean.',
              );
            }
            nextSettings[field.key] = rawValue;
          case 'number':
            if (rawValue is! num || !rawValue.isFinite) {
              throw ValidationError(
                'Setting "${field.key}" must be a finite number.',
              );
            }
            nextSettings[field.key] = rawValue;
          case 'select':
            if (rawValue is! String) {
              throw ValidationError('Setting "${field.key}" must be a string.');
            }
            if (field.options.isNotEmpty && !field.options.contains(rawValue)) {
              throw ValidationError(
                'Setting "${field.key}" must be one of: ${field.options.join(', ')}.',
              );
            }
            nextSettings[field.key] = rawValue;
          default:
            if (rawValue is! String) {
              throw ValidationError('Setting "${field.key}" must be a string.');
            }
            nextSettings[field.key] = rawValue;
        }
      }
      final updated = database.metadataExtensions.updateSettings(
        normalizedId,
        nextSettings,
        now: clock(),
      );
      pool.evict(normalizedId);
      notifyChanged();
      return <String, Object?>{
        'extensionId': updated.id,
        'fields': serializeRedactedSettingFields(updated, manifest),
      };
    });
  }

  /// Executes an extension's declared `manifest.auth.login` flow in Dart,
  /// storing only the resulting session cookie header on success.
  Future<Map<String, Object?>> loginExtension(
    String extensionId,
    Map<String, Object?> rawBody, {
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    final normalizedId = PortalSerializers.validateSafeId(
      extensionId,
      label: 'extension id',
    );
    return runSerialized(normalizedId, () async {
      final record = requireInstalled(normalizedId);
      requireAdultPolicyAllowed(
        allowAdult: allowAdult,
        contentRating: record.contentRating,
      );
      final manifest = parseManifest(record);
      final loginSpec = manifest.authLogin;
      if (loginSpec == null) {
        throw ValidationError(
          'Extension "$normalizedId" does not support account sign-in.',
        );
      }
      final rawCredentials =
          rawBody.length == 1 &&
              rawBody.containsKey('credentials') &&
              rawBody['credentials'] is Map
          ? Map<String, Object?>.from(rawBody['credentials'] as Map)
          : rawBody;
      final fieldsByKey = <String, MetadataAuthFieldSpec>{
        for (final field in loginSpec.fields) field.key: field,
      };
      final credentials = <String, String>{};
      for (final entry in rawCredentials.entries) {
        if (!fieldsByKey.containsKey(entry.key)) {
          throw ValidationError(
            'Unknown login field "${entry.key}" for extension "$normalizedId".',
          );
        }
        final value = entry.value;
        if (value is! String) {
          throw ValidationError('Login field "${entry.key}" must be a string.');
        }
        credentials[entry.key] = value;
      }
      for (final field in loginSpec.fields) {
        final value = credentials[field.key];
        final isBlank =
            value == null ||
            value.isEmpty ||
            (field.type == 'text' && value.trim().isEmpty);
        if (field.required && isBlank) {
          throw ValidationError('Missing required login field "${field.key}".');
        }
        if (field.type == 'secret' && value != null && value.isNotEmpty) {
          redactor.register(value);
        }
      }

      final host = await getHost(normalizedId);
      final MetadataLoginResult result;
      try {
        result = await host.invokeLogin(credentials: credentials);
      } finally {
        host.close();
      }
      if (result.ok && result.cookieHeader != null) {
        _registerCookieHeaderSecrets(result.cookieHeader!);
        final nextSettings = Map<String, Object?>.from(record.settings)
          ..[loginSpec.sessionCookieSettingKey] = result.cookieHeader!;
        final updated = database.metadataExtensions.updateSettings(
          normalizedId,
          nextSettings,
          now: clock(),
        );
        pool.evict(normalizedId);
        notifyChanged();
        return <String, Object?>{
          'ok': true,
          if (result.accountLabel != null) 'accountLabel': result.accountLabel,
          'fields': serializeRedactedSettingFields(updated, manifest),
        };
      }
      return <String, Object?>{
        'ok': false,
        'challenge': result.challenge,
        'message': safeErrorSummary(result.message ?? 'Sign-in failed.'),
      };
    });
  }

  /// Clears the stored session cookie for an extension declaring
  /// `manifest.auth.login`.
  Future<Map<String, Object?>> logoutExtension(
    String extensionId, {
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    final normalizedId = PortalSerializers.validateSafeId(
      extensionId,
      label: 'extension id',
    );
    return runSerialized(normalizedId, () async {
      final record = requireInstalled(normalizedId);
      requireAdultPolicyAllowed(
        allowAdult: allowAdult,
        contentRating: record.contentRating,
      );
      final manifest = parseManifest(record);
      final loginSpec = manifest.authLogin;
      if (loginSpec == null) {
        throw ValidationError(
          'Extension "$normalizedId" does not support account sign-in.',
        );
      }
      final nextSettings = Map<String, Object?>.from(record.settings)
        ..remove(loginSpec.sessionCookieSettingKey);
      final updated = database.metadataExtensions.updateSettings(
        normalizedId,
        nextSettings,
        now: clock(),
      );
      pool.evict(normalizedId);
      notifyChanged();
      return <String, Object?>{
        'ok': true,
        'fields': serializeRedactedSettingFields(updated, manifest),
      };
    });
  }

  /// Returns whether [record] has all required settings configured (including
  /// `TMDB_API_KEY` env fallback for built-in `tmdb`).
  bool isConfigured(MetadataExtensionRecord record) {
    final manifest = tryParseManifest(record);
    if (manifest == null) {
      return false;
    }
    final effective = resolveEffectiveSettings(record);
    for (final field in manifest.settings) {
      if (!field.required) {
        continue;
      }
      final value = effective[field.key];
      if (value == null || (value is String && value.trim().isEmpty)) {
        return false;
      }
    }
    if (record.isBuiltin && record.id == 'tmdb') {
      final apiKey = effective['apiKey'];
      return apiKey is String && apiKey.trim().isNotEmpty;
    }
    return true;
  }

  /// Resolves runtime settings for [record], applying `TMDB_API_KEY` env
  /// fallback when built-in `tmdb` has no explicit stored `apiKey`.
  Map<String, Object?> resolveEffectiveSettings(
    MetadataExtensionRecord record,
  ) {
    final effective = Map<String, Object?>.from(record.settings);
    if (record.isBuiltin && record.id == 'tmdb') {
      final stored = effective['apiKey'];
      final hasStored = stored is String && stored.trim().isNotEmpty;
      final envKey = config.tmdbApiKey;
      if (!hasStored && envKey != null && envKey.isNotEmpty) {
        effective['apiKey'] = envKey;
      }
    }
    return effective;
  }

  /// Preserves only settings whose sensitivity and injection target hosts are
  /// compatible with [nextManifest] across extension upgrades.
  Map<String, Object?> preserveSafeSettingsOnUpgrade(
    MetadataExtensionRecord existing,
    MetadataExtensionManifest nextManifest,
  ) {
    final prevManifest = tryParseManifest(existing);
    if (prevManifest == null) {
      return const <String, Object?>{};
    }
    final prevFieldsByKey = <String, MetadataSettingField>{
      for (final field in prevManifest.settings) field.key: field,
    };
    final nextFieldsByKey = <String, MetadataSettingField>{
      for (final field in nextManifest.settings) field.key: field,
    };
    final prevManifestHosts = prevManifest.hosts.toSet();
    final nextManifestHosts = nextManifest.hosts.toSet();
    final preserved = <String, Object?>{};
    for (final entry in existing.settings.entries) {
      final prevField = prevFieldsByKey[entry.key];
      final nextField = nextFieldsByKey[entry.key];
      if (prevField == null || nextField == null) {
        continue;
      }
      final prevSensitive = prevField.secret || prevField.inject != null;
      final nextSensitive = nextField.secret || nextField.inject != null;
      if (!prevSensitive && nextSensitive) {
        continue;
      }
      if (prevSensitive) {
        if (!nextSensitive) {
          continue;
        }
        final prevInject = prevField.inject;
        final nextInject = nextField.inject;
        if (prevInject == null && nextInject != null) {
          continue;
        }
        if (prevInject != null) {
          if (nextInject == null ||
              nextInject.kind != prevInject.kind ||
              nextInject.name != prevInject.name) {
            continue;
          }
          final prevHosts = (prevInject.hosts ?? prevManifestHosts.toList())
              .toSet();
          final nextHosts = (nextInject.hosts ?? nextManifestHosts.toList())
              .toSet();
          if (!prevHosts.containsAll(nextHosts)) {
            continue;
          }
        }
      }
      preserved[entry.key] = entry.value;
    }
    return preserved;
  }

  /// Serializes extension setting fields with all secret values redacted.
  List<Map<String, Object?>> serializeRedactedSettingFields(
    MetadataExtensionRecord record,
    MetadataExtensionManifest? manifest,
  ) {
    if (manifest == null) {
      return const <Map<String, Object?>>[];
    }
    final result = <Map<String, Object?>>[];
    for (final field in manifest.settings) {
      final isSensitive = field.secret || field.inject != null;
      final stored = record.settings[field.key];
      final hasStored =
          stored != null && (stored is! String || stored.isNotEmpty);
      final usesEnvFallback =
          !hasStored &&
          isSensitive &&
          record.isBuiltin &&
          record.id == 'tmdb' &&
          field.key == 'apiKey' &&
          config.tmdbApiKey != null &&
          config.tmdbApiKey!.isNotEmpty;
      final hasValue = hasStored || usesEnvFallback;
      result.add(<String, Object?>{
        'key': field.key,
        'label': field.label,
        'type': field.type,
        'secret': isSensitive,
        'required': field.required,
        if (field.description != null) 'description': field.description,
        if (field.defaultValue != null) 'defaultValue': field.defaultValue,
        if (field.options.isNotEmpty) 'options': field.options,
        'hasValue': hasValue,
        'usesEnvFallback': usesEnvFallback,
        if (!isSensitive && hasStored) 'value': stored,
        if (!isSensitive && !hasStored && field.defaultValue != null)
          'value': field.defaultValue,
      });
    }
    return result;
  }

  /// Returns `true` when [record] holds a non-empty value for [key].
  static bool hasSettingValue(MetadataExtensionRecord record, String key) {
    final value = record.settings[key];
    return value is String ? value.trim().isNotEmpty : value != null;
  }

  /// Throws `403 adult_policy_denied` when [allowAdult] is `false` and
  /// [contentRating] is `'adult'`.
  static void requireAdultPolicyAllowed({
    required bool allowAdult,
    required String contentRating,
  }) {
    if (!allowAdult && contentRating == 'adult') {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }
  }

  static MetadataExtensionManifest parseManifest(
    MetadataExtensionRecord record,
  ) => MetadataExtensionManifest.fromJson(
    record.manifest,
    fallbackId: record.id,
  );

  static MetadataExtensionManifest? tryParseManifest(
    MetadataExtensionRecord record,
  ) {
    try {
      return parseManifest(record);
    } on ValidationError {
      return null;
    }
  }

  void _registerCookieHeaderSecrets(String rawCookieHeader) {
    final pairs = parseCookieHeaderPairs(rawCookieHeader);
    redactor.register(rawCookieHeader);
    for (final pairValue in pairs.values) {
      if (pairValue.length >= _minCookieSecretLength) {
        redactor.register(pairValue);
      }
    }
  }
}
