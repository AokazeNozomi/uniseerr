import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart' as shelf;

import '../../indexers/prowlarr_client.dart';
import '../../indexers/qbittorrent_client.dart';
import '../../indexers/remote_path_mapper.dart';
import '../../indexers/sabnzbd_client.dart';
import '../../security/argon2_ffi.dart';
import '../../security/rate_limiter.dart';
import '../../security/secret_redactor.dart';
import '../../security/shelf_security_middleware.dart';
import '../auth/auth_config.dart';
import '../auth/auth_repository.dart';
import '../auth/auth_service.dart';
import '../fulfillment/keigosub_client.dart';
import '../fulfillment/webhook_dispatcher.dart';

/// Shared server configuration contract for `*arr` receiver applications.
abstract interface class ArrServerConfig implements ArrAuthConfig {
  String? get keigosubUrl;
  String? get keigosubApiKey;
  String? get prowlarrUrl;
  String? get prowlarrApiKey;
  String? get sabnzbdUrl;
  String? get sabnzbdApiKey;
  String? get qbittorrentUrl;
  String? get qbittorrentUsername;
  String? get qbittorrentPassword;
  List<RemotePathMapping> get remotePathMappings;
  String? get webhookUrl;
  String? get webhookSecret;
  String get webhookInstanceId;
  String? get staticDir;
}

/// Shared external integration clients and [AuthService] bootstrapped identically
/// by Inkarr and Phonarr.
final class ArrServerIntegrations {
  const ArrServerIntegrations({
    required this.keigoSubClient,
    required this.webhookDispatcher,
    required this.prowlarrClient,
    required this.sabnzbdClient,
    required this.qbittorrentClient,
    required this.remotePathMapper,
    required this.authService,
  });

  /// Constructs shared integration clients and [AuthService] from [config].
  factory ArrServerIntegrations.create({
    required ArrServerConfig config,
    required AuthRepository authRepository,
    required Directory dataDirectory,
    required String sessionCookieName,
    required String webhookLoggerName,
    required SecretRedactor redactor,
    PasswordHasher? passwordHasher,
    BoundedRateLimiter? rateLimiter,
    http.Client? keigoSubHttpClient,
    http.Client? prowlarrHttpClient,
    http.Client? sabnzbdHttpClient,
    http.Client? qbittorrentHttpClient,
    http.Client? webhookHttpClient,
    String? Function(shelf.Request request)? directHostResolver,
    Logger? webhookLogger,
    DateTime Function()? clock,
  }) {
    KeigoSubClient? keigoSubClient;
    WebhookDispatcher? webhookDispatcher;
    ProwlarrClient? prowlarrClient;
    SabnzbdClient? sabnzbdClient;
    QbittorrentClient? qbittorrentClient;
    try {
      keigoSubClient = KeigoSubClient(
        baseUrl: config.keigosubUrl,
        apiKey: config.keigosubApiKey,
        httpClient: keigoSubHttpClient,
        redactor: redactor,
      );
      webhookDispatcher = WebhookDispatcher(
        webhookUrl: config.webhookUrl,
        webhookSecret: config.webhookSecret,
        instanceId: config.webhookInstanceId,
        httpClient: webhookHttpClient,
        redactor: redactor,
        logger: webhookLogger ?? Logger(webhookLoggerName),
        clock: clock,
      );
      prowlarrClient =
          config.prowlarrUrl != null && config.prowlarrApiKey != null
          ? ProwlarrClient(
              baseUrl: config.prowlarrUrl!,
              apiKey: config.prowlarrApiKey!,
              httpClient: prowlarrHttpClient,
              redactor: redactor,
            )
          : null;
      sabnzbdClient = config.sabnzbdUrl != null && config.sabnzbdApiKey != null
          ? SabnzbdClient(
              baseUrl: config.sabnzbdUrl!,
              apiKey: config.sabnzbdApiKey!,
              httpClient: sabnzbdHttpClient,
              redactor: redactor,
            )
          : null;
      qbittorrentClient =
          config.qbittorrentUrl != null &&
              config.qbittorrentUsername != null &&
              config.qbittorrentPassword != null
          ? QbittorrentClient(
              baseUrl: config.qbittorrentUrl!,
              username: config.qbittorrentUsername!,
              password: config.qbittorrentPassword!,
              httpClient: qbittorrentHttpClient,
              redactor: redactor,
            )
          : null;
      final remotePathMapper = config.remotePathMappings.isNotEmpty
          ? RemotePathMapper(
              mappings: config.remotePathMappings,
              allowedLocalRoot: dataDirectory,
            )
          : null;
      final authService = AuthService(
        config: config,
        authRepository: authRepository,
        sessionCookieName: sessionCookieName,
        passwordHasher: passwordHasher,
        rateLimiter: rateLimiter,
        directHostResolver: directHostResolver,
        clock: clock,
      );
      return ArrServerIntegrations(
        keigoSubClient: keigoSubClient,
        webhookDispatcher: webhookDispatcher,
        prowlarrClient: prowlarrClient,
        sabnzbdClient: sabnzbdClient,
        qbittorrentClient: qbittorrentClient,
        remotePathMapper: remotePathMapper,
        authService: authService,
      );
    } catch (_) {
      keigoSubClient?.close();
      webhookDispatcher?.close();
      prowlarrClient?.close();
      sabnzbdClient?.close();
      qbittorrentClient?.close();
      rethrow;
    }
  }

  final KeigoSubClient keigoSubClient;
  final WebhookDispatcher webhookDispatcher;
  final ProwlarrClient? prowlarrClient;
  final SabnzbdClient? sabnzbdClient;
  final QbittorrentClient? qbittorrentClient;
  final RemotePathMapper? remotePathMapper;
  final AuthService authService;

  /// Closes all owned HTTP integration clients.
  void close() {
    keigoSubClient.close();
    webhookDispatcher.close();
    prowlarrClient?.close();
    sabnzbdClient?.close();
    qbittorrentClient?.close();
  }
}

/// Wraps [routerHandler] in the shared `*arr` security middleware pipeline
/// (domain error redaction, security headers preserving explicit CSP and
/// Cache-Control, and same-origin CSRF enforcement).
shelf.Handler createArrShelfPipeline({
  required ArrAuthConfig config,
  required shelf.Handler routerHandler,
  required SecretRedactor redactor,
  required Logger logger,
  String? Function(shelf.Request request)? directHostResolver,
}) {
  return const shelf.Pipeline()
      .addMiddleware(domainErrorMiddleware(redactor: redactor, logger: logger))
      .addMiddleware(
        securityHeadersMiddleware(
          preserveStricterCsp: true,
          preserveExplicitCacheControl: true,
        ),
      )
      .addMiddleware(
        sameOriginCsrfMiddleware(
          proxyPolicy: config.trustedProxyPolicy,
          publicBaseUrl: config.publicBaseUrl,
          directHostResolver: directHostResolver,
          redactor: redactor,
        ),
      )
      .addHandler(routerHandler);
}
