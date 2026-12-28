import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:uniseerr_providers/uniseerr_providers.dart';

import 'clients/anilist_client.dart';
import 'clients/oidc_client.dart';
import 'clients/tmdb_client.dart';
import 'config/uniseerr_config.dart';
import 'routes/admin_routes.dart';
import 'routes/auth_routes.dart';
import 'routes/discover_routes.dart';
import 'routes/docs_routes.dart';
import 'routes/extension_routes.dart';
import 'routes/library_routes.dart';
import 'routes/request_routes.dart';
import 'routes/route_registry.dart';
import 'routes/watch_rule_routes.dart';
import 'routes/webhook_routes.dart';
import 'services/admin_service.dart';
import 'services/auth_service.dart';
import 'services/cover_store.dart';
import 'services/discover_service.dart';
import 'services/integration_service.dart';
import 'services/library_sync_service.dart';
import 'services/metadata_extension_service.dart';
import 'services/portal_scheduler.dart';
import 'services/request_service.dart';
import 'services/watch_rule_service.dart';
import 'services/webhook_service.dart';
import 'storage/uniseerr_database.dart';

/// Explicit outbound HTTP transport policy separating security constraints
/// across UniSeerr's cover proxy, notifications, OIDC, metadata catalogs,
/// internal `*arr`/media-server calls, and large extras downloads.
final class UniseerrTransports {
  UniseerrTransports({
    required this.coverPublicClient,
    required this.notificationPublicClient,
    required this.oidcPublicClient,
    required this.catalogPublicClient,
    required this.internalClient,
    required this.extrasInternalClient,
    List<http.Client> ownedClients = const <http.Client>[],
  }) : _ownedClients = List<http.Client>.unmodifiable(ownedClients);

  final http.Client? coverPublicClient;
  final http.Client? notificationPublicClient;
  final http.Client? oidcPublicClient;
  final http.Client? catalogPublicClient;
  final http.Client internalClient;
  final http.Client extrasInternalClient;
  final List<http.Client> _ownedClients;

  /// Closes every transport owned by this policy object.
  void close() {
    for (final client in _ownedClients) {
      client.close();
    }
  }
}

/// Assembled UniSeerr HTTP application, services, and route registry.
class UniseerrApp {
  UniseerrApp({
    required this.config,
    required this.database,
    required this.redactor,
    required this.transports,
    required this.authService,
    required this.integrationService,
    required this.metadataExtensionService,
    required this.coverStore,
    required this.discoverService,
    required this.requestService,
    required this.librarySyncService,
    required this.watchRuleService,
    required this.portalScheduler,
    required this.webhookService,
    required this.adminService,
    required this.routeRegistry,
    required this.handler,
    this.tmdbClient,
    this.anilistClient,
    this.oidcClient,
    required this.ownsDatabase,
    this.ownsMetadataExtensionService = true,
  });

  final UniseerrConfig config;
  final UniseerrDatabase database;
  final SecretRedactor redactor;
  final UniseerrTransports transports;
  final AuthService authService;
  final IntegrationService integrationService;
  final MetadataExtensionService metadataExtensionService;
  final CoverStore coverStore;
  final DiscoverService discoverService;
  final RequestService requestService;
  final LibrarySyncService librarySyncService;
  final WatchRuleService watchRuleService;
  final PortalScheduler portalScheduler;
  final WebhookService webhookService;
  final AdminService adminService;
  final RouteRegistry routeRegistry;
  final shelf.Handler handler;
  final TmdbClient? tmdbClient;
  final AniListClient? anilistClient;
  final OidcClient? oidcClient;
  final bool ownsDatabase;
  final bool ownsMetadataExtensionService;

  /// Builds a fully wired [UniseerrApp] with strict security middleware,
  /// authenticated zero-CDN `/api-docs`, allowlisted `/swagger-ui/<file>`, and
  /// SPA fallback blocking case-insensitive `/api`, `/api-docs`, and
  /// `/swagger-ui` prefixes.
  factory UniseerrApp.create({
    required UniseerrConfig config,
    UniseerrDatabase? database,
    PasswordHasher? passwordHasher,
    BoundedRateLimiter? loginRateLimiter,
    BoundedRateLimiter? oidcLoginRateLimiter,
    OidcClient? oidcClient,
    TmdbClient? tmdbClient,
    AniListClient? anilistClient,
    MetadataExtensionService? metadataExtensionService,
    http.Client? internalHttpClient,
    http.Client? extrasInternalHttpClient,
    http.Client? publicCoverHttpClient,
    http.Client? notificationHttpClient,
    http.Client? oidcHttpClient,
    http.Client? extensionRepoHttpClient,
    http.Client? metadataHttpClient,
    Directory? builtinProvidersDir,
    ProviderPool? providerPool,
    Duration? discoverExtensionTimeout,
    SecretRedactor? redactor,
    Logger? logger,
    String openApiPath = 'docs/api/openapi.yaml',
    bool? allowLocalFallback,
    String? Function(shelf.Request request)? directHostResolver,
    DateTime Function()? clock,
  }) {
    final ownsDatabase = database == null;
    final resolvedDatabase =
        database ?? UniseerrDatabase.open(config.databasePath);
    final ownedHttpClients = <http.Client>[];
    MetadataExtensionService? resolvedMetadataExtensionService;
    CoverStore? coverStore;
    TmdbClient? resolvedTmdbClient;
    AniListClient? resolvedAniListClient;
    OidcClient? resolvedOidcClient;

    try {
      final resolvedRedactor = redactor ?? SecretRedactor();
      config.registerSecrets(resolvedRedactor);

      final storedSfwWebhook = resolvedDatabase.getSetting('sfwWebhookUrl');
      final storedAdultWebhook = resolvedDatabase.getSetting('adultWebhookUrl');
      final storedWebhookSecret = resolvedDatabase.getSetting('webhookSecret');
      resolvedRedactor
        ..register(storedSfwWebhook)
        ..register(storedAdultWebhook)
        ..register(storedWebhookSecret);

      final coverPublicClient =
          publicCoverHttpClient ??
          PublicHttpClient(
            httpsOnly: true,
            maxRedirects: 0,
            exactHostOnly: true,
            maxResponseBytes: CoverStore.defaultMaxImageBytes,
          );
      if (publicCoverHttpClient == null) {
        ownedHttpClients.add(coverPublicClient);
      }

      final resolvedNotificationClient =
          notificationHttpClient ?? PublicHttpClient(httpsOnly: false);
      if (notificationHttpClient == null) {
        ownedHttpClients.add(resolvedNotificationClient);
      }

      final needsOidcClient =
          oidcClient == null &&
          config.authMode == AuthMode.oidc &&
          config.oidcConfigured;
      final resolvedOidcHttpClient =
          oidcHttpClient ??
          (needsOidcClient ? PublicHttpClient(httpsOnly: true) : null);
      if (oidcHttpClient == null && resolvedOidcHttpClient != null) {
        ownedHttpClients.add(resolvedOidcHttpClient);
      }

      final hasLegacyCatalogOverride =
          tmdbClient != null || anilistClient != null;
      final pooledCatalogHttpClient =
          hasLegacyCatalogOverride &&
              ((tmdbClient == null &&
                      config.tmdbApiKey != null &&
                      config.tmdbApiKey!.isNotEmpty) ||
                  (anilistClient == null && config.anilistEnabled))
          ? PublicHttpClient(
              httpsOnly: true,
              allowedHosts: const <String>{
                'api.themoviedb.org',
                'graphql.anilist.co',
              },
              maxRedirects: 0,
            )
          : null;
      if (pooledCatalogHttpClient != null) {
        ownedHttpClients.add(pooledCatalogHttpClient);
      }

      final resolvedInternalHttpClient =
          internalHttpClient ?? NoRedirectHttpClient();
      if (internalHttpClient == null) {
        ownedHttpClients.add(resolvedInternalHttpClient);
      }

      final resolvedExtrasInternalHttpClient =
          extrasInternalHttpClient ??
          (internalHttpClient ??
              NoRedirectHttpClient(
                maxResponseBytes: LibrarySyncService.defaultMaxExtraFileBytes,
              ));
      if (extrasInternalHttpClient == null && internalHttpClient == null) {
        ownedHttpClients.add(resolvedExtrasInternalHttpClient);
      }

      final transports = UniseerrTransports(
        coverPublicClient: coverPublicClient,
        notificationPublicClient: resolvedNotificationClient,
        oidcPublicClient: resolvedOidcHttpClient,
        catalogPublicClient: pooledCatalogHttpClient,
        internalClient: resolvedInternalHttpClient,
        extrasInternalClient: resolvedExtrasInternalHttpClient,
        ownedClients: ownedHttpClients,
      );

      resolvedOidcClient =
          oidcClient ??
          (needsOidcClient
              ? OidcClient(
                  issuerUrl: config.oidcIssuerUrl!,
                  clientId: config.oidcClientId!,
                  clientSecret: config.oidcClientSecret,
                  httpClient: resolvedOidcHttpClient,
                  redactor: resolvedRedactor,
                  clock: clock,
                )
              : null);

      resolvedTmdbClient =
          tmdbClient ??
          (hasLegacyCatalogOverride &&
                  config.tmdbApiKey != null &&
                  config.tmdbApiKey!.isNotEmpty
              ? TmdbClient(
                  apiKey: config.tmdbApiKey!,
                  httpClient: pooledCatalogHttpClient,
                  redactor: resolvedRedactor,
                )
              : null);

      resolvedAniListClient =
          anilistClient ??
          (hasLegacyCatalogOverride && config.anilistEnabled
              ? AniListClient(
                  httpClient: pooledCatalogHttpClient,
                  redactor: resolvedRedactor,
                )
              : null);

      resolvedMetadataExtensionService =
          metadataExtensionService ??
          MetadataExtensionService(
            database: resolvedDatabase,
            config: config,
            builtinProvidersDir: builtinProvidersDir,
            pool: providerPool,
            publicHttpClient: extensionRepoHttpClient,
            metadataHttpClient: metadataHttpClient,
            redactor: resolvedRedactor,
            logger: logger,
            clock: clock,
          );

      final authService = AuthService(
        database: resolvedDatabase,
        config: config,
        passwordHasher: passwordHasher,
        loginRateLimiter: loginRateLimiter,
        oidcLoginRateLimiter: oidcLoginRateLimiter,
        oidcClient: resolvedOidcClient,
        allowLocalFallback: allowLocalFallback ?? config.oidcAllowLocalFallback,
        redactor: resolvedRedactor,
        clock: clock,
      );

      final integrationService = IntegrationService(
        database: resolvedDatabase,
        redactor: resolvedRedactor,
        httpClient: resolvedInternalHttpClient,
        clock: clock,
      );

      coverStore = CoverStore(
        configDir: config.configDir,
        database: resolvedDatabase,
        integrationService: integrationService,
        publicHttpClient: coverPublicClient,
        internalHttpClient: resolvedInternalHttpClient,
        allowedCoverHostsProvider:
            resolvedMetadataExtensionService.approvedCoverHosts,
        redactor: resolvedRedactor,
        logger: logger,
      );

      final discoverService = DiscoverService(
        database: resolvedDatabase,
        config: config,
        integrationService: integrationService,
        coverStore: coverStore,
        metadataExtensionService: resolvedMetadataExtensionService,
        tmdbClient: resolvedTmdbClient,
        anilistClient: resolvedAniListClient,
        extensionTimeout:
            discoverExtensionTimeout ?? DiscoverService.defaultExtensionTimeout,
        redactor: resolvedRedactor,
        logger: logger,
      );
      if (metadataExtensionService == null) {
        resolvedMetadataExtensionService.onChanged =
            discoverService.invalidateCache;
      }

      final requestService = RequestService(
        database: resolvedDatabase,
        config: config,
        integrationService: integrationService,
        coverStore: coverStore,
        httpClient: resolvedInternalHttpClient,
        notificationHttpClient: resolvedNotificationClient,
        redactor: resolvedRedactor,
        logger: logger,
        clock: clock,
      );

      final librarySyncService = LibrarySyncService(
        database: resolvedDatabase,
        integrationService: integrationService,
        coverStore: coverStore,
        httpClient: resolvedInternalHttpClient,
        extrasHttpClient: resolvedExtrasInternalHttpClient,
        redactor: resolvedRedactor,
        logger: logger,
        clock: clock,
      );

      final watchRuleService = WatchRuleService(
        database: resolvedDatabase,
        discoverService: discoverService,
        config: config,
        requestService: requestService,
        redactor: resolvedRedactor,
        logger: logger,
        clock: clock,
      );

      final portalScheduler = PortalScheduler(
        librarySyncService: librarySyncService,
        requestService: requestService,
        watchRuleService: watchRuleService,
        librarySyncInterval: Duration(
          minutes: config.librarySyncIntervalMinutes,
        ),
        requestPollInterval: Duration(
          seconds: config.requestPollIntervalSeconds,
        ),
        watchRuleInterval: Duration(minutes: config.watchRuleIntervalMinutes),
        redactor: resolvedRedactor,
        logger: logger,
      );

      final webhookService = WebhookService(
        database: resolvedDatabase,
        requestService: requestService,
        clock: clock,
      );

      final adminService = AdminService(
        database: resolvedDatabase,
        config: config,
        authService: authService,
        integrationService: integrationService,
        coverStore: coverStore,
        discoverService: discoverService,
        watchRuleService: watchRuleService,
        redactor: resolvedRedactor,
      );

      final routeRegistry = RouteRegistry();
      registerDocsRoutes(
        routeRegistry,
        authService: authService,
        openApiPath: openApiPath,
        staticDir: config.staticDir,
      );
      registerAuthRoutes(routeRegistry, authService: authService);
      registerDiscoverRoutes(
        routeRegistry,
        authService: authService,
        discoverService: discoverService,
        coverStore: coverStore,
      );
      registerRequestRoutes(
        routeRegistry,
        authService: authService,
        requestService: requestService,
      );
      registerLibraryRoutes(
        routeRegistry,
        authService: authService,
        librarySyncService: librarySyncService,
      );
      registerWatchRuleRoutes(
        routeRegistry,
        authService: authService,
        watchRuleService: watchRuleService,
      );
      registerAdminRoutes(
        routeRegistry,
        authService: authService,
        adminService: adminService,
      );
      registerExtensionRoutes(
        routeRegistry,
        authService: authService,
        metadataExtensionService: resolvedMetadataExtensionService,
      );
      registerWebhookRoutes(routeRegistry, webhookService: webhookService);

      final fallbackHandler = createSpaFallbackHandler(
        staticDirectory: config.staticDir,
        reservedPrefixes: _reservedPrefixes,
      );
      final apiHandler = shelf.Cascade()
          .add(routeRegistry.router.call)
          .add(fallbackHandler)
          .handler;

      final csrfMiddleware = sameOriginCsrfMiddleware(
        proxyPolicy: config.trustedProxies,
        publicBaseUrl: config.publicBaseUrl,
        directHostResolver: directHostResolver,
        redactor: resolvedRedactor,
      );

      shelf.Handler csrfWrapper(shelf.Handler inner) {
        final guarded = csrfMiddleware(inner);
        return (shelf.Request request) {
          if (_isFulfillmentWebhookPost(request)) {
            return inner(request);
          }
          return guarded(request);
        };
      }

      shelf.Handler directHostContextMiddleware(shelf.Handler inner) {
        if (directHostResolver == null) {
          return inner;
        }
        return (shelf.Request request) {
          final resolvedHost = directHostResolver(request);
          final nextContext = <String, Object>{
            directHostResolvedContextKey: true,
            directHostContextKey: ?resolvedHost,
          };
          return inner(request.change(context: nextContext));
        };
      }

      final handler = const shelf.Pipeline()
          .addMiddleware(directHostContextMiddleware)
          .addMiddleware(
            securityHeadersMiddleware(
              preserveStricterCsp: true,
              isNoStorePath: (uri) =>
                  matchesReservedPathPrefix(uri, _reservedPrefixes),
            ),
          )
          .addMiddleware(
            domainErrorMiddleware(redactor: resolvedRedactor, logger: logger),
          )
          .addMiddleware(csrfWrapper)
          .addHandler(apiHandler);

      return UniseerrApp(
        config: config,
        database: resolvedDatabase,
        redactor: resolvedRedactor,
        transports: transports,
        authService: authService,
        integrationService: integrationService,
        metadataExtensionService: resolvedMetadataExtensionService,
        coverStore: coverStore,
        discoverService: discoverService,
        requestService: requestService,
        librarySyncService: librarySyncService,
        watchRuleService: watchRuleService,
        portalScheduler: portalScheduler,
        webhookService: webhookService,
        adminService: adminService,
        routeRegistry: routeRegistry,
        handler: handler,
        tmdbClient: tmdbClient == null ? resolvedTmdbClient : null,
        anilistClient: anilistClient == null ? resolvedAniListClient : null,
        oidcClient: oidcClient == null ? resolvedOidcClient : null,
        ownsDatabase: ownsDatabase,
        ownsMetadataExtensionService: metadataExtensionService == null,
      );
    } catch (_) {
      coverStore?.close();
      if (metadataExtensionService == null) {
        resolvedMetadataExtensionService?.close();
      }
      if (tmdbClient == null) {
        resolvedTmdbClient?.close();
      }
      if (anilistClient == null) {
        resolvedAniListClient?.close();
      }
      if (oidcClient == null) {
        resolvedOidcClient?.close();
      }
      for (final client in ownedHttpClients) {
        client.close();
      }
      if (ownsDatabase) {
        resolvedDatabase.close();
      }
      rethrow;
    }
  }

  /// Releases owned resources cleanly.
  void close() {
    coverStore.close();
    if (ownsMetadataExtensionService) {
      metadataExtensionService.close();
    }
    tmdbClient?.close();
    anilistClient?.close();
    oidcClient?.close();
    transports.close();
    if (ownsDatabase) {
      database.close();
    }
  }

  static bool _isFulfillmentWebhookPost(shelf.Request request) {
    if (request.method.toUpperCase() != 'POST') {
      return false;
    }
    final normalizedPath = '/${request.url.path}';
    const prefix = '/api/v1/webhooks/fulfillment/';
    if (!normalizedPath.startsWith(prefix)) {
      return false;
    }
    final remainder = normalizedPath.substring(prefix.length);
    return remainder.isNotEmpty && !remainder.contains('/');
  }

  static const Set<String> _reservedPrefixes = <String>{
    'api',
    'api-docs',
    'swagger-ui',
  };
}
