import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Immutable runtime configuration loaded from environment variables.
@immutable
final class InkarrConfig implements ArrServerConfig {
  InkarrConfig({
    this.port = 8092,
    this.bindHost = '0.0.0.0',
    this.configDir = '/config',
    this.dataDir = '/data',
    this.mangaDir = '/data/media/manga',
    this.doujinshiDir = '/data/doujinshi',
    this.authMode = AuthMode.local,
    this.publicBaseUrl,
    this.trustedProxies,
    this.apiKey,
    this.runnerUrl,
    this.runnerToken,
    this.komgaUrl,
    this.komgaApiKey,
    this.komgaUsername,
    this.komgaPassword,
    this.komgaLibraryId,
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
    this.webhookInstanceId = 'inkarr',
    this.staticDir,
    this.anilistEnabled = true,
    this.chapterMonitorTickMinutes = 60,
  }) : trustedProxyPolicy = TrustedProxyPolicy.parse(trustedProxies),
       remotePathMappings = RemotePathMapping.parseJsonList(
         remotePathMappingsJson,
       ) {
    if (chapterMonitorTickMinutes < 0) {
      throw ArgumentError.value(
        chapterMonitorTickMinutes,
        'chapterMonitorTickMinutes',
        'Must be >= 0 (0 disables background scheduler).',
      );
    }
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
    if (mangaDir.trim().isEmpty) {
      throw ArgumentError.value(mangaDir, 'mangaDir', 'Must not be empty.');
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
  factory InkarrConfig.fromEnvironment([Map<String, String>? environment]) {
    final env = environment ?? Platform.environment;
    final rawPort = _nonEmpty(env['PORT']);
    final port = rawPort == null ? 8092 : int.tryParse(rawPort);
    if (port == null) {
      throw FormatException('Invalid PORT value "$rawPort".');
    }
    final rawAuthMode = _nonEmpty(env['AUTH_MODE']);
    final rawMonitorTick = _nonEmpty(env['CHAPTER_MONITOR_TICK_MINUTES']);
    final chapterMonitorTickMinutes = rawMonitorTick == null
        ? 60
        : int.tryParse(rawMonitorTick);
    if (chapterMonitorTickMinutes == null || chapterMonitorTickMinutes < 0) {
      throw FormatException(
        'Invalid CHAPTER_MONITOR_TICK_MINUTES value "$rawMonitorTick".',
      );
    }
    return InkarrConfig(
      port: port,
      bindHost: _nonEmpty(env['BIND_HOST']) ?? '0.0.0.0',
      configDir: _nonEmpty(env['CONFIG_DIR']) ?? '/config',
      dataDir: _nonEmpty(env['DATA_DIR']) ?? '/data',
      mangaDir: _nonEmpty(env['MANGA_DIR']) ?? '/data/media/manga',
      doujinshiDir: _nonEmpty(env['DOUJINSHI_DIR']) ?? '/data/doujinshi',
      authMode: rawAuthMode == null
          ? AuthMode.local
          : AuthMode.parse(rawAuthMode),
      publicBaseUrl: _nonEmpty(env['PUBLIC_BASE_URL']),
      trustedProxies: _nonEmpty(env['TRUSTED_PROXIES']),
      apiKey: _nonEmpty(env['API_KEY']),
      runnerUrl: _nonEmpty(env['RUNNER_URL']),
      runnerToken: _nonEmpty(env['RUNNER_TOKEN']),
      komgaUrl: _nonEmpty(env['KOMGA_URL']),
      komgaApiKey: _nonEmpty(env['KOMGA_API_KEY']),
      komgaUsername: _nonEmpty(env['KOMGA_USERNAME']),
      komgaPassword: _nonEmpty(env['KOMGA_PASSWORD']),
      komgaLibraryId: _nonEmpty(env['KOMGA_LIBRARY_ID']),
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
      webhookInstanceId: _nonEmpty(env['WEBHOOK_INSTANCE_ID']) ?? 'inkarr',
      staticDir: _nonEmpty(env['STATIC_DIR']),
      anilistEnabled: _parseBool(env['ANILIST_ENABLED'], defaultValue: true),
      chapterMonitorTickMinutes: chapterMonitorTickMinutes,
    );
  }

  final int port;
  final String bindHost;
  final String configDir;
  final String dataDir;
  final String mangaDir;
  final String doujinshiDir;
  @override
  final AuthMode authMode;
  @override
  final String? publicBaseUrl;
  final String? trustedProxies;
  @override
  final TrustedProxyPolicy trustedProxyPolicy;
  @override
  final String? apiKey;
  final String? runnerUrl;
  final String? runnerToken;
  final String? komgaUrl;
  final String? komgaApiKey;
  final String? komgaUsername;
  final String? komgaPassword;
  final String? komgaLibraryId;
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
  final bool anilistEnabled;
  final int chapterMonitorTickMinutes;

  String get databasePath => path.join(configDir, 'Inkarr.db');
  String get extensionsDirectory => path.join(configDir, 'extensions');
  String get coversDirectory => path.join(configDir, 'covers');

  @override
  bool get hasValidTrustedProxyPolicy => trustedProxyPolicy.isValid;

  /// Registers every configured credential value with [redactor].
  void registerSecrets(SecretRedactor redactor) {
    redactor
      ..register(apiKey)
      ..register(runnerToken)
      ..register(komgaApiKey)
      ..register(komgaPassword)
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
    'mangaDir': mangaDir,
    'doujinshiDir': doujinshiDir,
    'authMode': authMode.wireValue,
    'publicBaseUrl': publicBaseUrl,
    'trustedProxiesConfigured': trustedProxyPolicy.isConfigured,
    'trustedProxiesValid': hasValidTrustedProxyPolicy,
    'apiKeyConfigured': _isSet(apiKey),
    'runnerUrl': runnerUrl,
    'runnerTokenConfigured': _isSet(runnerToken),
    'komgaUrl': komgaUrl,
    'komgaApiKeyConfigured': _isSet(komgaApiKey),
    'komgaUsernameConfigured': _isSet(komgaUsername),
    'komgaPasswordConfigured': _isSet(komgaPassword),
    'komgaLibraryId': komgaLibraryId,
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
    'anilistEnabled': anilistEnabled,
    'chapterMonitorTickMinutes': chapterMonitorTickMinutes,
  };

  static bool _parseBool(String? raw, {required bool defaultValue}) {
    final trimmed = _nonEmpty(raw);
    if (trimmed == null) {
      return defaultValue;
    }
    switch (trimmed.toLowerCase()) {
      case 'true':
      case '1':
      case 'yes':
        return true;
      case 'false':
      case '0':
      case 'no':
        return false;
      default:
        throw FormatException(
          'Invalid ANILIST_ENABLED value "$trimmed". Expected a boolean.',
        );
    }
  }

  static String? _nonEmpty(String? raw) {
    if (raw == null) {
      return null;
    }
    final trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static bool _isSet(String? value) => value != null && value.isNotEmpty;
}
