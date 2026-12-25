import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

/// Authentication mode governing browser access to Phonarr.
enum AuthMode {
  local('local'),
  external('external');

  const AuthMode(this.wireValue);

  final String wireValue;

  /// Parses an `AUTH_MODE` value, throwing [FormatException] for unknown modes.
  static AuthMode parse(String raw) {
    final normalized = raw.trim().toLowerCase();
    for (final mode in AuthMode.values) {
      if (mode.wireValue == normalized) {
        return mode;
      }
    }
    throw FormatException(
      'Invalid AUTH_MODE "$raw". Expected "local" or "external".',
    );
  }
}

/// Immutable runtime configuration loaded from environment variables.
@immutable
final class PhonarrConfig {
  PhonarrConfig({
    this.port = 8090,
    this.bindHost = '0.0.0.0',
    this.configDir = '/config',
    this.dataDir = '/data',
    this.asmrDir = '/data/media/asmr',
    this.doujinshiDir = '/data/doujinshi',
    this.authMode = AuthMode.local,
    this.trustedProxies,
    this.publicBaseUrl,
    this.apiKey,
    this.runnerUrl,
    this.runnerToken,
    this.jellyfinUrl,
    this.jellyfinApiKey,
    this.jellyfinAsmrLibraryId,
    this.keigosubUrl,
    this.keigosubApiKey,
    this.prowlarrUrl,
    this.prowlarrApiKey,
    this.sabnzbdUrl,
    this.sabnzbdApiKey,
    this.qbittorrentUrl,
    this.qbittorrentUsername,
    this.qbittorrentPassword,
    this.remotePathMappingsJson,
    this.webhookUrl,
    this.webhookSecret,
    this.webhookInstanceId = 'phonarr',
    this.staticDir,
  }) : trustedProxyPolicy = TrustedProxyPolicy.parse(trustedProxies),
       remotePathMappings = List<RemotePathMapping>.unmodifiable(
         _parseRemotePathMappings(remotePathMappingsJson),
       ) {
    if (port < 1 || port > 65535) {
      throw ArgumentError.value(port, 'port', 'Must be between 1 and 65535.');
    }
    if (bindHost.trim().isEmpty) {
      throw ArgumentError.value(bindHost, 'bindHost', 'Must not be empty.');
    }
    if (configDir.trim().isEmpty) {
      throw ArgumentError.value(configDir, 'configDir', 'Must not be empty.');
    }
    if (dataDir.trim().isEmpty) {
      throw ArgumentError.value(dataDir, 'dataDir', 'Must not be empty.');
    }
    if (asmrDir.trim().isEmpty) {
      throw ArgumentError.value(asmrDir, 'asmrDir', 'Must not be empty.');
    }
    if (doujinshiDir.trim().isEmpty) {
      throw ArgumentError.value(
        doujinshiDir,
        'doujinshiDir',
        'Must not be empty.',
      );
    }
  }

  /// Loads configuration from [environment] (defaults to `Platform.environment`).
  factory PhonarrConfig.fromEnvironment([Map<String, String>? environment]) {
    final env = environment ?? Platform.environment;
    final rawPort = _nonEmpty(env['PORT']);
    final port = rawPort == null ? 8090 : int.tryParse(rawPort);
    if (port == null) {
      throw FormatException('Invalid PORT value "$rawPort".');
    }
    final rawAuthMode = _nonEmpty(env['AUTH_MODE']);
    return PhonarrConfig(
      port: port,
      bindHost: _nonEmpty(env['BIND_HOST']) ?? '0.0.0.0',
      configDir: _nonEmpty(env['CONFIG_DIR']) ?? '/config',
      dataDir: _nonEmpty(env['DATA_DIR']) ?? '/data',
      asmrDir: _nonEmpty(env['ASMR_DIR']) ?? '/data/media/asmr',
      doujinshiDir: _nonEmpty(env['DOUJINSHI_DIR']) ?? '/data/doujinshi',
      authMode: rawAuthMode == null
          ? AuthMode.local
          : AuthMode.parse(rawAuthMode),
      trustedProxies: _nonEmpty(env['TRUSTED_PROXIES']),
      publicBaseUrl: _nonEmpty(env['PUBLIC_BASE_URL']),
      apiKey: _nonEmpty(env['API_KEY']),
      runnerUrl: _nonEmpty(env['RUNNER_URL']),
      runnerToken: _nonEmpty(env['RUNNER_TOKEN']),
      jellyfinUrl: _nonEmpty(env['JELLYFIN_URL']),
      jellyfinApiKey: _nonEmpty(env['JELLYFIN_API_KEY']),
      jellyfinAsmrLibraryId: _nonEmpty(env['JELLYFIN_ASMR_LIBRARY_ID']),
      keigosubUrl: _nonEmpty(env['KEIGOSUB_URL']),
      keigosubApiKey: _nonEmpty(env['KEIGOSUB_API_KEY']),
      prowlarrUrl: _nonEmpty(env['PROWLARR_URL']),
      prowlarrApiKey: _nonEmpty(env['PROWLARR_API_KEY']),
      sabnzbdUrl: _nonEmpty(env['SABNZBD_URL']),
      sabnzbdApiKey: _nonEmpty(env['SABNZBD_API_KEY']),
      qbittorrentUrl: _nonEmpty(env['QBITTORRENT_URL']),
      qbittorrentUsername: _nonEmpty(env['QBITTORRENT_USERNAME']),
      qbittorrentPassword: _nonEmpty(env['QBITTORRENT_PASSWORD']),
      remotePathMappingsJson: _nonEmpty(env['REMOTE_PATH_MAPPINGS_JSON']),
      webhookUrl: _nonEmpty(env['WEBHOOK_URL']),
      webhookSecret: _nonEmpty(env['WEBHOOK_SECRET']),
      webhookInstanceId: _nonEmpty(env['WEBHOOK_INSTANCE_ID']) ?? 'phonarr',
      staticDir: _nonEmpty(env['STATIC_DIR']),
    );
  }

  final int port;
  final String bindHost;
  final String configDir;
  final String dataDir;
  final String asmrDir;
  final String doujinshiDir;
  final AuthMode authMode;
  final String? trustedProxies;
  final TrustedProxyPolicy trustedProxyPolicy;
  final String? publicBaseUrl;
  final String? apiKey;
  final String? runnerUrl;
  final String? runnerToken;
  final String? jellyfinUrl;
  final String? jellyfinApiKey;
  final String? jellyfinAsmrLibraryId;
  final String? keigosubUrl;
  final String? keigosubApiKey;
  final String? prowlarrUrl;
  final String? prowlarrApiKey;
  final String? sabnzbdUrl;
  final String? sabnzbdApiKey;
  final String? qbittorrentUrl;
  final String? qbittorrentUsername;
  final String? qbittorrentPassword;
  final String? remotePathMappingsJson;
  final List<RemotePathMapping> remotePathMappings;
  final String? webhookUrl;
  final String? webhookSecret;
  final String webhookInstanceId;
  final String? staticDir;

  String get databasePath => path.join(configDir, 'Phonarr.db');
  String get extensionsDirectory => path.join(configDir, 'extensions');
  String get coversDirectory => path.join(configDir, 'covers');
  String get providerCookiesDirectory =>
      path.join(configDir, 'provider_sessions');
  String get stagingDirectory => path.join(asmrDir, '.staging');

  bool get hasValidTrustedProxyPolicy =>
      trustedProxyPolicy.isConfigured &&
      trustedProxyPolicy.invalidEntries.isEmpty &&
      trustedProxyPolicy.networks.isNotEmpty;

  /// Registers every configured credential value with [redactor].
  void registerSecrets(SecretRedactor redactor) {
    redactor
      ..register(apiKey)
      ..register(runnerToken)
      ..register(jellyfinApiKey)
      ..register(keigosubApiKey)
      ..register(prowlarrApiKey)
      ..register(sabnzbdApiKey)
      ..register(qbittorrentPassword)
      ..register(webhookSecret);
  }

  /// Returns a safe summary containing only non-secret URLs/paths and boolean
  /// flags indicating which credentials and integrations are configured.
  Map<String, Object?> toRedactedSummary() => <String, Object?>{
    'port': port,
    'bindHost': bindHost,
    'configDir': configDir,
    'dataDir': dataDir,
    'asmrDir': asmrDir,
    'doujinshiDir': doujinshiDir,
    'authMode': authMode.wireValue,
    'trustedProxiesConfigured': trustedProxyPolicy.isConfigured,
    'trustedProxiesValid': hasValidTrustedProxyPolicy,
    'publicBaseUrl': publicBaseUrl,
    'apiKeyConfigured': _isSet(apiKey),
    'runnerUrl': runnerUrl,
    'runnerTokenConfigured': _isSet(runnerToken),
    'jellyfinUrl': jellyfinUrl,
    'jellyfinApiKeyConfigured': _isSet(jellyfinApiKey),
    'jellyfinAsmrLibraryId': jellyfinAsmrLibraryId,
    'keigosubUrl': keigosubUrl,
    'keigosubApiKeyConfigured': _isSet(keigosubApiKey),
    'prowlarrUrl': prowlarrUrl,
    'prowlarrApiKeyConfigured': _isSet(prowlarrApiKey),
    'sabnzbdUrl': sabnzbdUrl,
    'sabnzbdApiKeyConfigured': _isSet(sabnzbdApiKey),
    'qbittorrentUrl': qbittorrentUrl,
    'qbittorrentUsernameConfigured': _isSet(qbittorrentUsername),
    'qbittorrentPasswordConfigured': _isSet(qbittorrentPassword),
    'remotePathMappingsCount': remotePathMappings.length,
    'webhookUrl': webhookUrl,
    'webhookSecretConfigured': _isSet(webhookSecret),
    'webhookInstanceId': webhookInstanceId,
    'staticDirConfigured': _isSet(staticDir),
  };

  static String? _nonEmpty(String? raw) {
    if (raw == null) {
      return null;
    }
    final trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static bool _isSet(String? value) => value != null && value.isNotEmpty;

  static List<RemotePathMapping> _parseRemotePathMappings(String? rawJson) {
    if (rawJson == null || rawJson.trim().isEmpty) {
      return const <RemotePathMapping>[];
    }
    final decoded = jsonDecode(rawJson);
    if (decoded is! List) {
      throw const FormatException(
        'REMOTE_PATH_MAPPINGS_JSON must be a JSON array.',
      );
    }
    final result = <RemotePathMapping>[];
    for (final entry in decoded) {
      if (entry is! Map) {
        throw const FormatException(
          'Each entry in REMOTE_PATH_MAPPINGS_JSON must be an object.',
        );
      }
      result.add(
        RemotePathMapping.fromJson(<String, Object?>{
          for (final item in entry.entries)
            if (item.key is String) item.key as String: item.value,
        }),
      );
    }
    return result;
  }
}
