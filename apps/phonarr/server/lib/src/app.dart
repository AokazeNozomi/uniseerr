import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf_router/shelf_router.dart';
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'clients/jellyfin_notifier.dart';
import 'clients/runner_rpc_client.dart';
import 'config/phonarr_config.dart';
import 'pipeline/asmr_importer.dart';
import 'pipeline/audio_processor.dart';
import 'routes/extension_settings_routes.dart';
import 'routes/fulfillment_routes.dart';
import 'services/extension_service.dart';
import 'services/extras_service.dart';
import 'services/fulfillment_service.dart';
import 'services/job_worker.dart';
import 'services/library_promotion_service.dart';
import 'storage/phonarr_database.dart';

/// Assembled Phonarr core application wiring persistence, security middleware,
/// services, background worker, routers, and optional static SPA hosting.
final class PhonarrApp {
  PhonarrApp._({
    required this.config,
    required this.database,
    required this.redactor,
    required this.authService,
    required this.extensionService,
    required this.runnerClient,
    required this.coverCacheService,
    required this.audioProcessor,
    required this.asmrImporter,
    required this.libraryPromotionService,
    required this.extrasService,
    required this.jellyfinNotifier,
    required this._integrations,
    required this.keigoSubClient,
    required this.webhookDispatcher,
    required this.prowlarrClient,
    required this.sabnzbdClient,
    required this.qbittorrentClient,
    required this.fulfillmentService,
    required this.jobWorker,
    required this.registeredRoutes,
    required this.handler,
  });

  /// Constructs a wired [PhonarrApp] with optional test doubles for every
  /// external boundary (`http.Client`, [PasswordHasher], [CommandRunner],
  /// [BoundedRateLimiter], `directHostResolver`, and OpenAPI YAML).
  factory PhonarrApp.create({
    required PhonarrConfig config,
    PhonarrDatabase? database,
    SecretRedactor? redactor,
    PasswordHasher? passwordHasher,
    BoundedRateLimiter? rateLimiter,
    CommandRunner? commandRunner,
    http.Client? extensionHttpClient,
    http.Client? coverHttpClient,
    http.Client? runnerHttpClient,
    http.Client? jellyfinHttpClient,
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
    final effectiveLogger = logger ?? Logger('phonarr');
    final ownsDatabase = database == null;
    final effectiveDatabase =
        database ?? PhonarrDatabase.open(config.databasePath, clock: clock);

    RunnerRpcClient? runnerClient;
    JellyfinNotifier? jellyfinNotifier;
    ArrServerIntegrations? integrations;
    ExtensionService? extensionService;
    CoverCacheService? coverCacheService;

    try {
      final asmrDirectory = Directory(config.asmrDir);
      final doujinshiDirectory = Directory(config.doujinshiDir);
      final dataDirectory = Directory(config.dataDir);
      final extensionsDirectory = Directory(config.extensionsDirectory);
      final coversDirectory = Directory(config.coversDirectory);

      runnerClient = RunnerRpcClient(
        baseUrl: config.runnerUrl,
        token: config.runnerToken,
        httpClient: runnerHttpClient,
        redactor: effectiveRedactor,
      );

      jellyfinNotifier = JellyfinNotifier(
        baseUrl: config.jellyfinUrl,
        apiKey: config.jellyfinApiKey,
        libraryId: config.jellyfinAsmrLibraryId,
        httpClient: jellyfinHttpClient,
        redactor: effectiveRedactor,
        logger: effectiveLogger,
      );

      integrations = ArrServerIntegrations.create(
        config: config,
        authRepository: effectiveDatabase.auth,
        dataDirectory: dataDirectory,
        sessionCookieName: 'phonarr_session',
        webhookLoggerName: 'phonarr.webhook',
        redactor: effectiveRedactor,
        passwordHasher: passwordHasher,
        rateLimiter: rateLimiter,
        keigoSubHttpClient: keigoSubHttpClient,
        prowlarrHttpClient: prowlarrHttpClient,
        sabnzbdHttpClient: sabnzbdHttpClient,
        qbittorrentHttpClient: qbittorrentHttpClient,
        webhookHttpClient: webhookHttpClient,
        directHostResolver: directHostResolver,
        webhookLogger: logger,
        clock: clock,
      );
      final keigoSubClient = integrations.keigoSubClient;
      final webhookDispatcher = integrations.webhookDispatcher;
      final prowlarrClient = integrations.prowlarrClient;
      final sabnzbdClient = integrations.sabnzbdClient;
      final qbittorrentClient = integrations.qbittorrentClient;
      final remotePathMapper = integrations.remotePathMapper;
      final authService = integrations.authService;

      extensionService = ExtensionService(
        database: effectiveDatabase,
        extensionsDirectory: extensionsDirectory,
        runnerClient: runnerClient,
        publicHttpClient: extensionHttpClient,
        secretRedactor: effectiveRedactor,
        clock: clock,
      );

      coverCacheService = CoverCacheService(
        coversDirectory: coversDirectory,
        fetchRunnerMedia: (request) async =>
            base64Decode((await runnerClient!.fetchMedia(request)).base64Bytes),
        publicHttpClient: coverHttpClient,
        redactor: effectiveRedactor,
      );

      final audioProcessor = AudioProcessor(commandRunner: commandRunner);

      final asmrImporter = AsmrImporter(
        asmrDirectory: asmrDirectory,
        audioProcessor: audioProcessor,
      );

      final libraryPromotionService = LibraryPromotionService(
        database: effectiveDatabase,
        asmrImporter: asmrImporter,
        jellyfinNotifier: jellyfinNotifier,
        keigoSubClient: keigoSubClient,
        redactor: effectiveRedactor,
        logger: effectiveLogger,
        clock: clock,
      );

      final extrasService = ExtrasService(
        asmrDirectory: asmrDirectory,
        doujinshiDirectory: doujinshiDirectory,
        database: effectiveDatabase,
      );

      final fulfillmentService = FulfillmentService(
        database: effectiveDatabase,
        asmrDirectory: asmrDirectory,
        extensionService: extensionService,
        runnerClient: runnerClient,
        coverCacheService: coverCacheService,
        prowlarrClient: prowlarrClient,
        libraryPromotionService: libraryPromotionService,
        extrasService: extrasService,
        jellyfinNotifier: jellyfinNotifier,
        keigoSubClient: keigoSubClient,
        webhookDispatcher: webhookDispatcher,
        redactor: effectiveRedactor,
        clock: clock,
      );

      final jobWorker = JobWorker(
        database: effectiveDatabase,
        dataDirectory: dataDirectory,
        extensionService: extensionService,
        runnerClient: runnerClient,
        libraryPromotionService: libraryPromotionService,
        webhookDispatcher: webhookDispatcher,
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
        principalContextKey: 'phonarr.principal',
      );

      registerArrSystemDocsRoutes(
        appName: 'Phonarr',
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
        extrasService: extrasService,
      );
      registerExtensionAndSettingsRoutes(
        registry: registry,
        fulfillmentService: fulfillmentService,
        extensionService: extensionService,
      );

      final handler = createArrShelfPipeline(
        config: config,
        routerHandler: router.call,
        redactor: effectiveRedactor,
        logger: effectiveLogger,
        directHostResolver: directHostResolver,
      );

      return PhonarrApp._(
        config: config,
        database: effectiveDatabase,
        redactor: effectiveRedactor,
        authService: authService,
        extensionService: extensionService,
        runnerClient: runnerClient,
        coverCacheService: coverCacheService,
        audioProcessor: audioProcessor,
        asmrImporter: asmrImporter,
        libraryPromotionService: libraryPromotionService,
        extrasService: extrasService,
        jellyfinNotifier: jellyfinNotifier,
        integrations: integrations,
        keigoSubClient: keigoSubClient,
        webhookDispatcher: webhookDispatcher,
        prowlarrClient: prowlarrClient,
        sabnzbdClient: sabnzbdClient,
        qbittorrentClient: qbittorrentClient,
        fulfillmentService: fulfillmentService,
        jobWorker: jobWorker,
        registeredRoutes: registry.routes,
        handler: handler,
      );
    } catch (_) {
      jellyfinNotifier?.dispose();
      runnerClient?.close();
      integrations?.close();
      extensionService?.close();
      coverCacheService?.close();
      if (ownsDatabase) {
        effectiveDatabase.close();
      }
      rethrow;
    }
  }

  final PhonarrConfig config;
  final PhonarrDatabase database;
  final SecretRedactor redactor;
  final AuthService authService;
  final ExtensionService extensionService;
  final RunnerRpcClient runnerClient;
  final CoverCacheService coverCacheService;
  final AudioProcessor audioProcessor;
  final AsmrImporter asmrImporter;
  final LibraryPromotionService libraryPromotionService;
  final ExtrasService extrasService;
  final JellyfinNotifier jellyfinNotifier;
  final ArrServerIntegrations _integrations;
  final KeigoSubClient keigoSubClient;
  final WebhookDispatcher webhookDispatcher;
  final ProwlarrClient? prowlarrClient;
  final SabnzbdClient? sabnzbdClient;
  final QbittorrentClient? qbittorrentClient;
  final FulfillmentService fulfillmentService;
  final JobWorker jobWorker;
  final List<RegisteredRoute> registeredRoutes;
  final shelf.Handler handler;

  /// Stops background workers and closes database/HTTP resources.
  Future<void> close() async {
    await jobWorker.stop();
    jellyfinNotifier.dispose();
    runnerClient.close();
    _integrations.close();
    extensionService.close();
    coverCacheService.close();
    database.close();
  }
}
