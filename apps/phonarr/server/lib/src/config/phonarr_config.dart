import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Immutable runtime configuration loaded from environment variables.
@immutable
final class PhonarrConfig implements ArrServerConfig {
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
       remotePathMappings = RemotePathMapping.parseJsonList(
         remotePathMappingsJson,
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
  @override
  final AuthMode authMode;
  final String? trustedProxies;
  @override
  final TrustedProxyPolicy trustedProxyPolicy;
  @override
  final String? publicBaseUrl;
  @override
  final String? apiKey;
  final String? runnerUrl;
  final String? runnerToken;
  final String? jellyfinUrl;
  final String? jellyfinApiKey;
  final String? jellyfinAsmrLibraryId;
  @override
  final String? keigosubUrl;
  @override
  final String? keigosubApiKey;
  @override
  final String? prowlarrUrl;
  @override
  final String? prowlarrApiKey;
  @override
  final String? sabnzbdUrl;
  @override
  final String? sabnzbdApiKey;
  @override
  final String? qbittorrentUrl;
  @override
  final String? qbittorrentUsername;
  @override
  final String? qbittorrentPassword;
  final String? remotePathMappingsJson;
  @override
  final List<RemotePathMapping> remotePathMappings;
  @override
  final String? webhookUrl;
  @override
  final String? webhookSecret;
  @override
  final String webhookInstanceId;
  @override
  final String? staticDir;

  String get databasePath => path.join(configDir, 'Phonarr.db');
  String get extensionsDirectory => path.join(configDir, 'extensions');
  String get coversDirectory => path.join(configDir, 'covers');

  @override
  bool get hasValidTrustedProxyPolicy => trustedProxyPolicy.isValid;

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
}
