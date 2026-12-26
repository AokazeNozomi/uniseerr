import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf_static/shelf_static.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'clients/anilist_client.dart';
import 'clients/oidc_client.dart';
import 'clients/tmdb_client.dart';
import 'config/uniseerr_config.dart';
import 'routes/account_routes.dart';
import 'routes/admin_routes.dart';
import 'routes/auth_routes.dart';
import 'routes/discover_routes.dart';
import 'routes/docs_routes.dart';
import 'routes/library_routes.dart';
import 'routes/request_routes.dart';
import 'routes/route_registry.dart';
import 'routes/watch_rule_routes.dart';
import 'routes/webhook_routes.dart';
import 'services/auth_service.dart';
import 'services/cover_store.dart';
import 'services/discover_service.dart';
import 'services/integration_service.dart';
import 'services/library_sync_service.dart';
import 'services/request_service.dart';
import 'services/user_provider_service.dart';
import 'services/watch_rule_service.dart';
import 'services/webhook_service.dart';
import 'storage/uniseerr_database.dart';

/// Assembled UniSeerr HTTP application, services, and route registry.
class UniseerrApp {
  UniseerrApp({
    required this.config,
    required this.database,
    required this.redactor,
    required this.authService,
    required this.integrationService,
    required this.providerService,
    required this.coverStore,
    required this.discoverService,
    required this.requestService,
    required this.librarySyncService,
    required this.watchRuleService,
    required this.webhookService,
    required this.routeRegistry,
    required this.handler,
    this.tmdbClient,
    this.anilistClient,
    this.oidcClient,
    this._ownedHttpClients = const <http.Client>[],
    required this.ownsDatabase,
  });

  final UniseerrConfig config;
  final UniseerrDatabase database;
  final SecretRedactor redactor;
  final AuthService authService;
  final IntegrationService integrationService;
  final UserProviderService providerService;
  final CoverStore coverStore;
  final DiscoverService discoverService;
  final RequestService requestService;
  final LibrarySyncService librarySyncService;
  final WatchRuleService watchRuleService;
  final WebhookService webhookService;
  final RouteRegistry routeRegistry;
  final shelf.Handler handler;
  final TmdbClient? tmdbClient;
  final AniListClient? anilistClient;
  final OidcClient? oidcClient;
  final List<http.Client> _ownedHttpClients;
  final bool ownsDatabase;

  /// Builds a fully wired [UniseerrApp] with strict security middleware,
  /// authenticated zero-CDN `/api-docs`, allowlisted `/swagger-ui/<file>`, and
  /// SPA fallback blocking case-insensitive `/api`, `/api-docs`, and
  /// `/swagger-ui` prefixes.
  factory UniseerrApp.create({
    required UniseerrConfig config,
    UniseerrDatabase? database,
    PasswordHasher? passwordHasher,
    BoundedRateLimiter? loginRateLimiter,
    OidcClient? oidcClient,
    TmdbClient? tmdbClient,
    AniListClient? anilistClient,
    http.Client? internalHttpClient,
    http.Client? publicCoverHttpClient,
    http.Client? providerHttpClient,
    http.Client? notificationHttpClient,
    SecretRedactor? redactor,
    Logger? logger,
    String openApiPath = 'docs/api/openapi.yaml',
    bool allowLocalFallback = false,
    String? Function(shelf.Request request)? directHostResolver,
    DateTime Function()? clock,
  }) {
    final ownsDatabase = database == null;
    final resolvedDatabase =
        database ?? UniseerrDatabase.open(config.databasePath);
    final resolvedRedactor = redactor ?? SecretRedactor();
    config.registerSecrets(resolvedRedactor);

    final storedSfwWebhook = resolvedDatabase.getSetting('sfwWebhookUrl');
    final storedAdultWebhook = resolvedDatabase.getSetting('adultWebhookUrl');
    final storedWebhookSecret = resolvedDatabase.getSetting('webhookSecret');
    resolvedRedactor
      ..register(storedSfwWebhook)
      ..register(storedAdultWebhook)
      ..register(storedWebhookSecret);

    final ownedHttpClients = <http.Client>[];
    final needsPooledPublic =
        publicCoverHttpClient == null ||
        providerHttpClient == null ||
        notificationHttpClient == null ||
        (oidcClient == null &&
            config.authMode == AuthMode.oidc &&
            config.oidcConfigured);
    final pooledPublicHttpClient = needsPooledPublic
        ? PublicHttpClient(httpsOnly: true)
        : null;
    if (pooledPublicHttpClient != null) {
      ownedHttpClients.add(pooledPublicHttpClient);
    }

    final needsPooledCatalog =
        (tmdbClient == null &&
            config.tmdbApiKey != null &&
            config.tmdbApiKey!.isNotEmpty) ||
        (anilistClient == null && config.anilistEnabled);
    final pooledCatalogHttpClient = needsPooledCatalog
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

    final resolvedOidcClient =
        oidcClient ??
        (config.authMode == AuthMode.oidc && config.oidcConfigured
            ? OidcClient(
                issuerUrl: config.oidcIssuerUrl!,
                clientId: config.oidcClientId!,
                clientSecret: config.oidcClientSecret,
                httpClient: pooledPublicHttpClient,
                redactor: resolvedRedactor,
                clock: clock,
              )
            : null);

    final resolvedTmdbClient =
        tmdbClient ??
        (config.tmdbApiKey != null && config.tmdbApiKey!.isNotEmpty
            ? TmdbClient(
                apiKey: config.tmdbApiKey!,
                httpClient: pooledCatalogHttpClient,
                redactor: resolvedRedactor,
              )
            : null);

    final resolvedAniListClient =
        anilistClient ??
        (config.anilistEnabled
            ? AniListClient(
                httpClient: pooledCatalogHttpClient,
                redactor: resolvedRedactor,
              )
            : null);

    final authService = AuthService(
      database: resolvedDatabase,
      config: config,
      passwordHasher: passwordHasher,
      loginRateLimiter: loginRateLimiter,
      oidcClient: resolvedOidcClient,
      allowLocalFallback: allowLocalFallback,
      redactor: resolvedRedactor,
      clock: clock,
      directHostResolver: directHostResolver,
    );

    final integrationService = IntegrationService(
      database: resolvedDatabase,
      redactor: resolvedRedactor,
      httpClient: resolvedInternalHttpClient,
      clock: clock,
    );

    final coverStore = CoverStore(
      configDir: config.configDir,
      database: resolvedDatabase,
      integrationService: integrationService,
      publicHttpClient: publicCoverHttpClient ?? pooledPublicHttpClient,
      internalHttpClient: resolvedInternalHttpClient,
      redactor: resolvedRedactor,
    );

    final providerService = UserProviderService(
      configDir: config.configDir,
      database: resolvedDatabase,
      integrationService: integrationService,
      coverStore: coverStore,
      providerHttpClient: providerHttpClient ?? pooledPublicHttpClient,
      redactor: resolvedRedactor,
      clock: clock,
    );

    final discoverService = DiscoverService(
      database: resolvedDatabase,
      config: config,
      integrationService: integrationService,
      coverStore: coverStore,
      tmdbClient: resolvedTmdbClient,
      anilistClient: resolvedAniListClient,
    );

    final requestService = RequestService(
      database: resolvedDatabase,
      config: config,
      integrationService: integrationService,
      coverStore: coverStore,
      httpClient: resolvedInternalHttpClient,
      notificationHttpClient: notificationHttpClient ?? pooledPublicHttpClient,
      redactor: resolvedRedactor,
      clock: clock,
    );

    final librarySyncService = LibrarySyncService(
      database: resolvedDatabase,
      integrationService: integrationService,
      coverStore: coverStore,
      httpClient: resolvedInternalHttpClient,
      redactor: resolvedRedactor,
      clock: clock,
    );

    final watchRuleService = WatchRuleService(
      database: resolvedDatabase,
      discoverService: discoverService,
      clock: clock,
    );

    final webhookService = WebhookService(
      database: resolvedDatabase,
      requestService: requestService,
      clock: clock,
    );

    final routeRegistry = RouteRegistry();
    registerDocsRoutes(
      routeRegistry,
      authService: authService,
      openApiPath: openApiPath,
      staticDir: config.staticDir,
    );
    registerAuthRoutes(routeRegistry, authService: authService);
    registerAccountRoutes(
      routeRegistry,
      authService: authService,
      providerService: providerService,
    );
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
      integrationService: integrationService,
      coverStore: coverStore,
      discoverService: discoverService,
      watchRuleService: watchRuleService,
      redactor: resolvedRedactor,
    );
    registerWebhookRoutes(routeRegistry, webhookService: webhookService);

    final fallbackHandler = _createSpaOrNotFoundHandler(config.staticDir);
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

    final handler = const shelf.Pipeline()
        .addMiddleware(
          _securityHeadersPreservingSandboxMiddleware(
            isNoStorePath: _isReservedPath,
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
      authService: authService,
      integrationService: integrationService,
      providerService: providerService,
      coverStore: coverStore,
      discoverService: discoverService,
      requestService: requestService,
      librarySyncService: librarySyncService,
      watchRuleService: watchRuleService,
      webhookService: webhookService,
      routeRegistry: routeRegistry,
      handler: handler,
      tmdbClient: tmdbClient == null ? resolvedTmdbClient : null,
      anilistClient: anilistClient == null ? resolvedAniListClient : null,
      oidcClient: oidcClient == null ? resolvedOidcClient : null,
      ownedHttpClients: ownedHttpClients,
      ownsDatabase: ownsDatabase,
    );
  }

  /// Releases owned resources cleanly.
  void close() {
    providerService.close();
    coverStore.close();
    tmdbClient?.close();
    anilistClient?.close();
    oidcClient?.close();
    for (final client in _ownedHttpClients) {
      client.close();
    }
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

  static bool _isReservedPath(Uri uri) {
    final rawPath = uri.path;
    if (_matchesReservedPrefix(rawPath)) {
      return true;
    }
    try {
      final decodedPath = Uri.decodeComponent(rawPath);
      if (_matchesReservedPrefix(decodedPath)) {
        return true;
      }
      final firstSegment = uri.pathSegments
          .where((segment) => segment.isNotEmpty)
          .firstOrNull
          ?.toLowerCase();
      if (firstSegment != null) {
        if (_reservedPrefixes.contains(firstSegment) ||
            _matchesReservedPrefix(firstSegment)) {
          return true;
        }
      }
    } on FormatException {
      return true;
    } on ArgumentError {
      return true;
    }
    return false;
  }

  static bool _matchesReservedPrefix(String pathValue) {
    final normalized = pathValue.toLowerCase().replaceFirst(RegExp(r'^/+'), '');
    for (final prefix in _reservedPrefixes) {
      if (normalized == prefix || normalized.startsWith('$prefix/')) {
        return true;
      }
    }
    return false;
  }

  static shelf.Middleware _securityHeadersPreservingSandboxMiddleware({
    required bool Function(Uri uri) isNoStorePath,
  }) {
    final baselineMiddleware = securityHeadersMiddleware(
      isNoStorePath: isNoStorePath,
    );
    return (shelf.Handler innerHandler) {
      return (shelf.Request request) async {
        final innerResponse = await innerHandler(request);
        final existingCsp = innerResponse.headers['content-security-policy'];
        final wrapped = await baselineMiddleware((_) async => innerResponse)(
          request,
        );
        if (existingCsp == sandboxAssetContentSecurityPolicy) {
          return wrapped.change(
            headers: const <String, Object>{
              'content-security-policy': sandboxAssetContentSecurityPolicy,
            },
          );
        }
        return wrapped;
      };
    };
  }

  static shelf.Handler _createSpaOrNotFoundHandler(String? staticDir) {
    final hasStaticDir =
        staticDir != null &&
        staticDir.trim().isNotEmpty &&
        Directory(staticDir).existsSync();
    final staticHandler = hasStaticDir
        ? createStaticHandler(staticDir, defaultDocument: 'index.html')
        : null;
    final indexFile = hasStaticDir
        ? File(path.join(staticDir, 'index.html'))
        : null;

    return (shelf.Request request) async {
      if (_isReservedPath(request.url)) {
        return const NotFoundError('Route not found.').toShelfResponse();
      }
      if (staticHandler != null) {
        final staticResponse = await staticHandler(request);
        if (staticResponse.statusCode != 404) {
          return staticResponse;
        }
        if (request.method.toUpperCase() == 'GET' &&
            indexFile != null &&
            await indexFile.exists()) {
          return shelf.Response.ok(
            await indexFile.readAsBytes(),
            headers: const <String, Object>{
              'content-type': 'text/html; charset=utf-8',
              'cache-control': 'no-cache',
            },
          );
        }
      }
      return const NotFoundError('Route not found.').toShelfResponse();
    };
  }
}
