import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf_router/shelf_router.dart';
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:uniseerr_providers/uniseerr_providers.dart';

import 'clients/anilist_client.dart';
import 'clients/komga_notifier.dart';
import 'clients/runner_rpc_client.dart';
import 'config/inkarr_config.dart';
import 'pipeline/cbz_packager.dart';
import 'pipeline/library_scanner.dart';
import 'routes/extension_settings_routes.dart';
import 'routes/fulfillment_routes.dart';
import 'services/chapter_monitor_service.dart';
import 'services/extension_service.dart';
import 'services/fulfillment_service.dart';
import 'services/job_worker.dart';
import 'services/library_service.dart';
import 'services/metadata_hydrator.dart';
import 'storage/inkarr_database.dart';

/// Assembled Inkarr core application wiring persistence, security middleware,
/// services, background worker, routers, and optional static SPA hosting.
final class InkarrApp {
  InkarrApp._({
    required this.config,
    required this.database,
    required this.redactor,
    required this.authService,
    required this.extensionService,
    required this.runnerClient,
    required this.aniListClient,
    required this.coverCacheService,
    required this.cbzPackager,
    required this.libraryService,
    required this.metadataHydrator,
    required this.komgaNotifier,
    required this.keigoSubClient,
    required this.webhookDispatcher,
    required this.prowlarrClient,
    required this.sabnzbdClient,
    required this.qbittorrentClient,
    required this.fulfillmentService,
    required this.chapterMonitorService,
    required this.jobWorker,
    required this.registeredRoutes,
    required this.handler,
  });

  /// Constructs a wired [InkarrApp] with optional test doubles for every
  /// external boundary (`http.Client`, [PasswordHasher], [BoundedRateLimiter],
  /// `directHostResolver`, and OpenAPI YAML).
  factory InkarrApp.create({
    required InkarrConfig config,
    InkarrDatabase? database,
    SecretRedactor? redactor,
    PasswordHasher? passwordHasher,
    BoundedRateLimiter? rateLimiter,
    http.Client? aniListHttpClient,
    http.Client? extensionHttpClient,
    http.Client? coverHttpClient,
    http.Client? runnerHttpClient,
    http.Client? komgaHttpClient,
    http.Client? keigoSubHttpClient,
    http.Client? prowlarrHttpClient,
    http.Client? sabnzbdHttpClient,
    http.Client? qbittorrentHttpClient,
    http.Client? webhookHttpClient,
    String? Function(shelf.Request request)? directHostResolver,
    String? openApiYamlOverride,
    String? openApiSpecPath,
    Logger? logger,
    DateTime Function()? clock,
  }) {
    final effectiveRedactor = redactor ?? SecretRedactor();
    config.registerSecrets(effectiveRedactor);
    final effectiveLogger = logger ?? Logger('inkarr');
    final effectiveDatabase =
        database ?? InkarrDatabase.open(config.databasePath, clock: clock);

    final mangaDirectory = Directory(config.mangaDir);
    final doujinshiDirectory = Directory(config.doujinshiDir);
    final dataDirectory = Directory(config.dataDir);
    final extensionsDirectory = Directory(config.extensionsDirectory);
    final coversDirectory = Directory(config.coversDirectory);

    final aniListClient = AniListClient(httpClient: aniListHttpClient);

    final runnerClient = RunnerRpcClient(
      baseUrl: config.runnerUrl,
      token: config.runnerToken,
      httpClient: runnerHttpClient,
      redactor: effectiveRedactor,
    );

    final komgaNotifier = KomgaNotifier(
      baseUrl: config.komgaUrl,
      apiKey: config.komgaApiKey,
      username: config.komgaUsername,
      password: config.komgaPassword,
      libraryId: config.komgaLibraryId,
      httpClient: komgaHttpClient,
      redactor: effectiveRedactor,
      logger: effectiveLogger,
    );

    final keigoSubClient = KeigoSubClient(
      baseUrl: config.keigosubUrl,
      apiKey: config.keigosubApiKey,
      httpClient: keigoSubHttpClient,
      redactor: effectiveRedactor,
    );

    final webhookDispatcher = WebhookDispatcher(
      webhookUrl: config.webhookUrl,
      webhookSecret: config.webhookSecret,
      instanceId: config.webhookInstanceId,
      httpClient: webhookHttpClient,
      redactor: effectiveRedactor,
      logger: logger ?? Logger('inkarr.webhook'),
      clock: clock,
    );

    final prowlarrClient =
        config.prowlarrUrl != null && config.prowlarrApiKey != null
        ? ProwlarrClient(
            baseUrl: config.prowlarrUrl!,
            apiKey: config.prowlarrApiKey!,
            httpClient: prowlarrHttpClient,
            redactor: effectiveRedactor,
          )
        : null;

    final sabnzbdClient =
        config.sabnzbdUrl != null && config.sabnzbdApiKey != null
        ? SabnzbdClient(
            baseUrl: config.sabnzbdUrl!,
            apiKey: config.sabnzbdApiKey!,
            httpClient: sabnzbdHttpClient,
            redactor: effectiveRedactor,
          )
        : null;

    final qbittorrentClient =
        config.qbittorrentUrl != null &&
            config.qbittorrentUsername != null &&
            config.qbittorrentPassword != null
        ? QbittorrentClient(
            baseUrl: config.qbittorrentUrl!,
            username: config.qbittorrentUsername!,
            password: config.qbittorrentPassword!,
            httpClient: qbittorrentHttpClient,
            redactor: effectiveRedactor,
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
      authRepository: effectiveDatabase.auth,
      sessionCookieName: 'inkarr_session',
      passwordHasher: passwordHasher,
      rateLimiter: rateLimiter,
      directHostResolver: directHostResolver,
      clock: clock,
    );

    final extensionService = ExtensionService(
      database: effectiveDatabase,
      extensionsDirectory: extensionsDirectory,
      runnerClient: runnerClient,
      publicHttpClient: extensionHttpClient,
      secretRedactor: effectiveRedactor,
      clock: clock,
    );

    final coverCacheService = CoverCacheService(
      coversDirectory: coversDirectory,
      fetchRunnerMedia: (request) async =>
          base64Decode((await runnerClient.fetchMedia(request)).base64Bytes),
      directCoverHostsResolver: ProviderExtension.coverHosts,
      publicHttpClient: coverHttpClient,
    );

    final cbzPackager = CbzPackager(
      mangaDirectory: mangaDirectory,
      doujinshiDirectory: doujinshiDirectory,
      logger: effectiveLogger,
    );

    final libraryScanner = LibraryScanner(
      mangaDirectory: mangaDirectory,
      doujinshiDirectory: doujinshiDirectory,
      logger: effectiveLogger,
    );

    final libraryService = LibraryService(
      database: effectiveDatabase,
      cbzPackager: cbzPackager,
      libraryScanner: libraryScanner,
      komgaNotifier: komgaNotifier,
      clock: clock,
    );

    final metadataHydrator = MetadataHydrator(
      database: effectiveDatabase,
      cbzPackager: cbzPackager,
      aniListClient: aniListClient,
      extensionService: extensionService,
      runnerClient: runnerClient,
      komgaNotifier: komgaNotifier,
      coverCacheService: coverCacheService,
      logger: effectiveLogger,
      clock: clock,
    );

    final fulfillmentService = FulfillmentService(
      database: effectiveDatabase,
      extensionService: extensionService,
      runnerClient: runnerClient,
      aniListClient: aniListClient,
      coverCacheService: coverCacheService,
      prowlarrClient: prowlarrClient,
      libraryService: libraryService,
      metadataHydrator: metadataHydrator,
      keigoSubClient: keigoSubClient,
      webhookDispatcher: webhookDispatcher,
      anilistEnabled: config.anilistEnabled,
      clock: clock,
    );

    final chapterMonitorService = ChapterMonitorService(
      database: effectiveDatabase,
      extensionService: extensionService,
      runnerClient: runnerClient,
      libraryService: libraryService,
      fulfillmentService: fulfillmentService,
      tickInterval: Duration(minutes: config.chapterMonitorTickMinutes),
      redactor: effectiveRedactor,
      logger: effectiveLogger,
      clock: clock,
    );

    final jobWorker = JobWorker(
      database: effectiveDatabase,
      dataDirectory: dataDirectory,
      extensionService: extensionService,
      runnerClient: runnerClient,
      libraryService: libraryService,
      webhookDispatcher: webhookDispatcher,
      metadataHydrator: metadataHydrator,
      keigoSubClient: keigoSubClient,
      anilistEnabled: config.anilistEnabled,
      prowlarrClient: prowlarrClient,
      sabnzbdClient: sabnzbdClient,
      qbittorrentClient: qbittorrentClient,
      remotePathMapper: remotePathMapper,
      redactor: effectiveRedactor,
      logger: effectiveLogger,
      clock: clock,
    );

    final router = Router(
      notFoundHandler: createSpaFallbackHandler(
        staticDirectory: config.staticDir,
      ),
    );
    final registry = RouteRegistry(
      router: router,
      authService: authService,
      principalContextKey: 'inkarr.principal',
    );

    registerArrSystemDocsRoutes(
      appName: 'Inkarr',
      registry: registry,
      systemStatusProvider: () async =>
          (await fulfillmentService.getSystemStatus()).toJson(),
      summaryProvider: config.toRedactedSummary,
      staticDirectory: config.staticDir,
      openApiYamlOverride: openApiYamlOverride,
      openApiSpecPath: openApiSpecPath,
    );
    registerAuthRoutes(registry, authService);
    registerFulfillmentRoutes(
      registry: registry,
      fulfillmentService: fulfillmentService,
      coverCacheService: coverCacheService,
      libraryService: libraryService,
      chapterMonitorService: chapterMonitorService,
    );
    registerExtensionAndSettingsRoutes(
      registry: registry,
      extensionService: extensionService,
    );

    final handler = const shelf.Pipeline()
        .addMiddleware(
          domainErrorMiddleware(
            redactor: effectiveRedactor,
            logger: effectiveLogger,
          ),
        )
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
            redactor: effectiveRedactor,
          ),
        )
        .addHandler(router.call);

    return InkarrApp._(
      config: config,
      database: effectiveDatabase,
      redactor: effectiveRedactor,
      authService: authService,
      extensionService: extensionService,
      runnerClient: runnerClient,
      aniListClient: aniListClient,
      coverCacheService: coverCacheService,
      cbzPackager: cbzPackager,
      libraryService: libraryService,
      metadataHydrator: metadataHydrator,
      komgaNotifier: komgaNotifier,
      keigoSubClient: keigoSubClient,
      webhookDispatcher: webhookDispatcher,
      prowlarrClient: prowlarrClient,
      sabnzbdClient: sabnzbdClient,
      qbittorrentClient: qbittorrentClient,
      fulfillmentService: fulfillmentService,
      chapterMonitorService: chapterMonitorService,
      jobWorker: jobWorker,
      registeredRoutes: registry.routes,
      handler: handler,
    );
  }

  final InkarrConfig config;
  final InkarrDatabase database;
  final SecretRedactor redactor;
  final AuthService authService;
  final ExtensionService extensionService;
  final RunnerRpcClient runnerClient;
  final AniListClient aniListClient;
  final CoverCacheService coverCacheService;
  final CbzPackager cbzPackager;
  final LibraryService libraryService;
  final MetadataHydrator metadataHydrator;
  final KomgaNotifier komgaNotifier;
  final KeigoSubClient keigoSubClient;
  final WebhookDispatcher webhookDispatcher;
  final ProwlarrClient? prowlarrClient;
  final SabnzbdClient? sabnzbdClient;
  final QbittorrentClient? qbittorrentClient;
  final FulfillmentService fulfillmentService;
  final ChapterMonitorService chapterMonitorService;
  final JobWorker jobWorker;
  final List<RegisteredRoute> registeredRoutes;
  final shelf.Handler handler;

  /// Stops background workers and closes database/HTTP resources.
  Future<void> close() async {
    await chapterMonitorService.stop();
    await jobWorker.stop();
    komgaNotifier.dispose();
    keigoSubClient.close();
    aniListClient.close();
    runnerClient.close();
    webhookDispatcher.close();
    prowlarrClient?.close();
    sabnzbdClient?.close();
    qbittorrentClient?.close();
    extensionService.close();
    coverCacheService.close();
    database.close();
  }
}
