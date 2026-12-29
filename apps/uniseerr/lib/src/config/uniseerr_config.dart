import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/uniseerr_core.dart';

/// Supported authentication modes for UniSeerr.
enum AuthMode {
  local('local'),
  oidc('oidc'),
  external('external');

  const AuthMode(this.wireValue);

  final String wireValue;

  /// Parses an [AuthMode] value, throwing [FormatException] if unrecognized.
  static AuthMode parse(String rawValue) {
    final normalized = rawValue.trim().toLowerCase();
    for (final mode in AuthMode.values) {
      if (mode.wireValue == normalized) {
        return mode;
      }
    }
    throw FormatException(
      'Invalid AUTH_MODE "$rawValue". Expected one of: local, oidc, external.',
    );
  }
}

/// Pure `/config`-only runtime configuration for UniSeerr.
///
/// UniSeerr never reads `/data` paths, downloader credentials, or scraper
/// settings; all media acquisition is delegated via API to external services.
@immutable
final class UniseerrConfig {
  UniseerrConfig({
    this.port = 8080,
    this.bindHost = '0.0.0.0',
    this.configDir = '/config',
    this.authMode = AuthMode.local,
    this.publicBaseUrl,
    TrustedProxyPolicy? trustedProxies,
    this.allowAdultContent = false,
    this.tmdbApiKey,
    this.anilistEnabled = true,
    this.jpProxyUri,
    this.oidcIssuerUrl,
    this.oidcClientId,
    this.oidcClientSecret,
    this.oidcProviderName = 'OIDC',
    this.oidcScopes = 'openid profile email',
    Set<String> oidcAllowedGroups = const <String>{},
    Set<String> oidcAdminGroups = const <String>{},
    Set<String> oidcAdultGroups = const <String>{},
    this.oidcAutoLogin = false,
    this.oidcAllowLocalFallback = false,
    Set<String> externalAdminUsers = const <String>{},
    Set<String> externalAdminGroups = const <String>{},
    this.librarySyncIntervalMinutes = 15,
    this.requestPollIntervalSeconds = 60,
    this.staticDir,
  }) : trustedProxies = trustedProxies ?? TrustedProxyPolicy.parse(null),
       oidcAllowedGroups = _normalizeLowercaseSet(oidcAllowedGroups),
       oidcAdminGroups = _normalizeLowercaseSet(oidcAdminGroups),
       oidcAdultGroups = _normalizeLowercaseSet(oidcAdultGroups),
       externalAdminUsers = _normalizeLowercaseSet(externalAdminUsers),
       externalAdminGroups = _normalizeLowercaseSet(externalAdminGroups) {
    if (port < 1 || port > 65535) {
      throw ArgumentError.value(port, 'port', 'Must be between 1 and 65535.');
    }
    if (bindHost.trim().isEmpty) {
      throw ArgumentError.value(bindHost, 'bindHost', 'Must not be empty.');
    }
    if (configDir.trim().isEmpty) {
      throw ArgumentError.value(configDir, 'configDir', 'Must not be empty.');
    }
    if (librarySyncIntervalMinutes < 0) {
      throw ArgumentError.value(
        librarySyncIntervalMinutes,
        'librarySyncIntervalMinutes',
        'Must be >= 0.',
      );
    }
    if (requestPollIntervalSeconds < 0) {
      throw ArgumentError.value(
        requestPollIntervalSeconds,
        'requestPollIntervalSeconds',
        'Must be >= 0.',
      );
    }
  }

  /// Parses configuration from [environment] (defaults to
  /// [Platform.environment]), failing closed on malformed ports, booleans,
  /// auth modes, or `PUBLIC_BASE_URL`.
  factory UniseerrConfig.fromEnvironment([Map<String, String>? environment]) {
    final env = environment ?? Platform.environment;
    final port = _parsePort(env['PORT'], fallback: 8080);
    final bindHost = _optionalValue(env['BIND_HOST']) ?? '0.0.0.0';
    final configDir = _optionalValue(env['CONFIG_DIR']) ?? '/config';
    final rawAuthMode = _optionalValue(env['AUTH_MODE']);
    final authMode = rawAuthMode == null
        ? AuthMode.local
        : AuthMode.parse(rawAuthMode);

    final rawPublicBaseUrl = _optionalValue(env['PUBLIC_BASE_URL']);
    String? publicBaseUrl;
    if (rawPublicBaseUrl != null) {
      final normalized = normalizeOrigin(rawPublicBaseUrl);
      if (normalized == null) {
        throw FormatException(
          'Invalid PUBLIC_BASE_URL "$rawPublicBaseUrl". Expected a valid http:// or https:// origin.',
        );
      }
      publicBaseUrl = normalized;
    }

    final trustedProxies = TrustedProxyPolicy.parse(env['TRUSTED_PROXIES']);
    final allowAdultContent = _parseBoolean(
      env['ALLOW_ADULT_CONTENT'],
      name: 'ALLOW_ADULT_CONTENT',
      fallback: false,
    );
    final anilistEnabled = _parseBoolean(
      env['ANILIST_ENABLED'],
      name: 'ANILIST_ENABLED',
      fallback: true,
    );
    final jpProxyUri = _parseProxyUri(
      env['JP_PROXY_URL'],
      name: 'JP_PROXY_URL',
    );
    final oidcAutoLogin = _parseBoolean(
      env['OIDC_AUTO_LOGIN'],
      name: 'OIDC_AUTO_LOGIN',
      fallback: false,
    );
    final oidcAllowLocalFallback = _parseBoolean(
      env['OIDC_ALLOW_LOCAL_FALLBACK'],
      name: 'OIDC_ALLOW_LOCAL_FALLBACK',
      fallback: false,
    );

    return UniseerrConfig(
      port: port,
      bindHost: bindHost,
      configDir: configDir,
      authMode: authMode,
      publicBaseUrl: publicBaseUrl,
      trustedProxies: trustedProxies,
      allowAdultContent: allowAdultContent,
      tmdbApiKey: _optionalValue(env['TMDB_API_KEY']),
      anilistEnabled: anilistEnabled,
      jpProxyUri: jpProxyUri,
      oidcIssuerUrl: _optionalValue(env['OIDC_ISSUER_URL']),
      oidcClientId: _optionalValue(env['OIDC_CLIENT_ID']),
      oidcClientSecret: _optionalValue(env['OIDC_CLIENT_SECRET']),
      oidcProviderName: _optionalValue(env['OIDC_PROVIDER_NAME']) ?? 'OIDC',
      oidcScopes: _optionalValue(env['OIDC_SCOPES']) ?? 'openid profile email',
      oidcAllowedGroups: _parseCsvSet(
        env['OIDC_ALLOWED_GROUPS'],
        lowercase: true,
      ),
      oidcAdminGroups: _parseCsvSet(env['OIDC_ADMIN_GROUPS'], lowercase: true),
      oidcAdultGroups: _parseCsvSet(env['OIDC_ADULT_GROUPS'], lowercase: true),
      oidcAutoLogin: oidcAutoLogin,
      oidcAllowLocalFallback: oidcAllowLocalFallback,
      externalAdminUsers: _parseCsvSet(
        env['EXTERNAL_ADMIN_USERS'],
        lowercase: true,
      ),
      externalAdminGroups: _parseCsvSet(
        env['EXTERNAL_ADMIN_GROUPS'],
        lowercase: true,
      ),
      librarySyncIntervalMinutes: _parseNonNegativeInt(
        env['LIBRARY_SYNC_INTERVAL_MINUTES'],
        name: 'LIBRARY_SYNC_INTERVAL_MINUTES',
        fallback: 15,
      ),
      requestPollIntervalSeconds: _parseNonNegativeInt(
        env['REQUEST_POLL_INTERVAL_SECONDS'],
        name: 'REQUEST_POLL_INTERVAL_SECONDS',
        fallback: 60,
      ),
      staticDir: _optionalValue(env['STATIC_DIR']),
    );
  }

  final int port;
  final String bindHost;
  final String configDir;
  final AuthMode authMode;
  final String? publicBaseUrl;
  final TrustedProxyPolicy trustedProxies;
  final bool allowAdultContent;
  final String? tmdbApiKey;
  final bool anilistEnabled;
  final Uri? jpProxyUri;
  final String? oidcIssuerUrl;
  final String? oidcClientId;
  final String? oidcClientSecret;
  final String oidcProviderName;
  final String oidcScopes;
  final Set<String> oidcAllowedGroups;
  final Set<String> oidcAdminGroups;
  final Set<String> oidcAdultGroups;
  final bool oidcAutoLogin;
  final bool oidcAllowLocalFallback;
  final Set<String> externalAdminUsers;
  final Set<String> externalAdminGroups;
  final int librarySyncIntervalMinutes;
  final int requestPollIntervalSeconds;
  final String? staticDir;

  /// Path to UniSeerr's SQLite database inside [configDir].
  String get databasePath => path.join(configDir, 'UniSeerr.db');

  /// Whether minimum OIDC settings (`OIDC_ISSUER_URL` and `OIDC_CLIENT_ID`) are
  /// configured.
  bool get oidcConfigured =>
      oidcIssuerUrl != null &&
      oidcIssuerUrl!.isNotEmpty &&
      oidcClientId != null &&
      oidcClientId!.isNotEmpty;

  /// Registers all secret configuration values with [redactor].
  void registerSecrets(SecretRedactor redactor) {
    redactor
      ..register(tmdbApiKey)
      ..register(oidcClientSecret)
      ..registerUrl(jpProxyUri?.toString());
  }

  /// Returns a safe, non-secret diagnostic summary of this configuration.
  Map<String, Object?> toRedactedSummary() => <String, Object?>{
    'port': port,
    'bindHost': bindHost,
    'configDir': configDir,
    'authMode': authMode.wireValue,
    'publicBaseUrl': publicBaseUrl,
    'trustedProxiesConfigured': trustedProxies.isConfigured,
    'trustedProxyCount': trustedProxies.networks.length,
    'trustedProxyInvalidCount': trustedProxies.invalidEntries.length,
    'allowAdultContent': allowAdultContent,
    'tmdbApiKeyConfigured': tmdbApiKey != null && tmdbApiKey!.isNotEmpty,
    'anilistEnabled': anilistEnabled,
    'jpProxyConfigured': jpProxyUri != null,
    'oidcConfigured': oidcConfigured,
    'oidcIssuerUrl': oidcIssuerUrl,
    'oidcClientId': oidcClientId,
    'oidcClientSecretConfigured':
        oidcClientSecret != null && oidcClientSecret!.isNotEmpty,
    'oidcProviderName': oidcProviderName,
    'oidcScopes': oidcScopes,
    'oidcAllowedGroups': oidcAllowedGroups.toList(growable: false)..sort(),
    'oidcAdminGroups': oidcAdminGroups.toList(growable: false)..sort(),
    'oidcAdultGroups': oidcAdultGroups.toList(growable: false)..sort(),
    'oidcAutoLogin': oidcAutoLogin,
    'oidcAllowLocalFallback': oidcAllowLocalFallback,
    'externalAdminUsersConfigured': externalAdminUsers.isNotEmpty,
    'externalAdminUserCount': externalAdminUsers.length,
    'externalAdminGroupsConfigured': externalAdminGroups.isNotEmpty,
    'externalAdminGroupCount': externalAdminGroups.length,
    'librarySyncIntervalMinutes': librarySyncIntervalMinutes,
    'requestPollIntervalSeconds': requestPollIntervalSeconds,
    'staticDir': staticDir,
  };

  static int _parsePort(String? rawValue, {required int fallback}) {
    final trimmed = _optionalValue(rawValue);
    if (trimmed == null) {
      return fallback;
    }
    final parsed = int.tryParse(trimmed);
    if (parsed == null || parsed < 1 || parsed > 65535) {
      throw FormatException(
        'Invalid PORT "$rawValue". Expected an integer between 1 and 65535.',
      );
    }
    return parsed;
  }

  static int _parseNonNegativeInt(
    String? rawValue, {
    required String name,
    required int fallback,
  }) {
    final trimmed = _optionalValue(rawValue);
    if (trimmed == null) {
      return fallback;
    }
    final parsed = int.tryParse(trimmed);
    if (parsed == null || parsed < 0) {
      throw FormatException(
        'Invalid integer for $name: "$rawValue". Expected >= 0.',
      );
    }
    return parsed;
  }

  static bool _parseBoolean(
    String? rawValue, {
    required String name,
    required bool fallback,
  }) {
    final trimmed = _optionalValue(rawValue);
    if (trimmed == null) {
      return fallback;
    }
    return switch (trimmed.toLowerCase()) {
      'true' || '1' || 'yes' || 'on' => true,
      'false' || '0' || 'no' || 'off' => false,
      _ => throw FormatException('Invalid boolean for $name: "$rawValue".'),
    };
  }

  static Set<String> _parseCsvSet(String? rawValue, {bool lowercase = false}) {
    final trimmed = _optionalValue(rawValue);
    if (trimmed == null) {
      return const <String>{};
    }
    return <String>{
      for (final segment in trimmed.split(','))
        if (segment.trim().isNotEmpty)
          lowercase ? segment.trim().toLowerCase() : segment.trim(),
    };
  }

  static Set<String> _normalizeLowercaseSet(Set<String> values) {
    if (values.isEmpty) {
      return const <String>{};
    }
    return Set<String>.unmodifiable(<String>{
      for (final value in values)
        if (value.trim().isNotEmpty) value.trim().toLowerCase(),
    });
  }

  static Uri? _parseProxyUri(String? rawValue, {required String name}) {
    final trimmed = _optionalValue(rawValue);
    if (trimmed == null) {
      return null;
    }
    if (containsControlCharacters(trimmed)) {
      throw FormatException(
        'Invalid $name: control characters are disallowed.',
      );
    }
    final parsed = Uri.tryParse(trimmed);
    if (parsed == null) {
      throw FormatException('Invalid $name: malformed URL.');
    }
    final scheme = parsed.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      throw FormatException(
        'Invalid $name: expected http:// or https:// scheme.',
      );
    }
    if (parsed.host.isEmpty) {
      throw FormatException('Invalid $name: host must not be empty.');
    }
    if (parsed.hasPort && (parsed.port < 1 || parsed.port > 65535)) {
      throw FormatException('Invalid $name: port must be between 1 and 65535.');
    }
    return parsed;
  }

  static String? _optionalValue(String? rawValue) {
    if (rawValue == null) {
      return null;
    }
    final trimmed = rawValue.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
}
