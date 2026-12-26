import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf_router/shelf_router.dart';
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'clients/jellyfin_notifier.dart';
import 'clients/keigosub_client.dart';
import 'clients/runner_rpc_client.dart';
import 'config/phonarr_config.dart';
import 'pipeline/asmr_importer.dart';
import 'pipeline/audio_processor.dart';
import 'routes/extension_settings_routes.dart';
import 'routes/fulfillment_routes.dart';
import 'routes/system_docs_routes.dart';
import 'services/extension_service.dart';
import 'services/extras_service.dart';
import 'services/fulfillment_service.dart';
import 'services/job_worker.dart';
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
    required this.providerSession,
    required this.coverCacheService,
    required this.audioProcessor,
    required this.asmrImporter,
    required this.extrasService,
    required this.jellyfinNotifier,
    required this.keigoSubClient,
    required this.webhookDispatcher,
    required this.prowlarrClient,
    required this.sabnzbdClient,
    required this.qbittorrentClient,
    required this.fulfillmentService,
    required this.jobWorker,
    required this.registeredRoutes,
    required this.handler,
    required this._ownedHttpClients,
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
    http.Client? providerHttpClient,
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
    final effectiveDatabase =
        database ?? PhonarrDatabase.open(config.databasePath);
    final ownedHttpClients = <http.Client>[];

    final asmrDirectory = Directory(config.asmrDir);
    final doujinshiDirectory = Directory(config.doujinshiDir);
    final dataDirectory = Directory(config.dataDir);
    final extensionsDirectory = Directory(config.extensionsDirectory);
    final coversDirectory = Directory(config.coversDirectory);
    final providerCookiesDirectory = Directory(config.providerCookiesDirectory);

    final runnerClient = RunnerRpcClient(
      baseUrl: config.runnerUrl,
      token: config.runnerToken,
      httpClient: runnerHttpClient,
      redactor: effectiveRedactor,
    );

    final jellyfinNotifier = JellyfinNotifier(
      baseUrl: config.jellyfinUrl,
      apiKey: config.jellyfinApiKey,
      libraryId: config.jellyfinAsmrLibraryId,
      httpClient: jellyfinHttpClient,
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
      logger: logger ?? Logger('phonarr.webhook'),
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
      sessionCookieName: 'phonarr_session',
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
    );

    final coverCacheService = CoverCacheService(
      coversDirectory: coversDirectory,
      fetchRunnerMedia: (request) async =>
          base64Decode((await runnerClient.fetchMedia(request)).base64Bytes),
      publicHttpClient: coverHttpClient,
    );

    final providerSession = ProviderSession(
      cookiesDirectory: providerCookiesDirectory,
      httpClient: providerHttpClient,
      clock: clock,
      secretRedactor: effectiveRedactor,
    );

    final audioProcessor = AudioProcessor(commandRunner: commandRunner);

    final asmrImporter = AsmrImporter(
      asmrDirectory: asmrDirectory,
      database: effectiveDatabase,
      audioProcessor: audioProcessor,
      jellyfinNotifier: jellyfinNotifier,
      keigoSubClient: keigoSubClient,
      logger: effectiveLogger,
    );

    final extrasService = ExtrasService(
      asmrDirectory: asmrDirectory,
      doujinshiDirectory: doujinshiDirectory,
      database: effectiveDatabase,
    );

    final fulfillmentService = FulfillmentService(
      providerSession: providerSession,
      database: effectiveDatabase,
      asmrDirectory: asmrDirectory,
      extensionService: extensionService,
      runnerClient: runnerClient,
      coverCacheService: coverCacheService,
      prowlarrClient: prowlarrClient,
      asmrImporter: asmrImporter,
      extrasService: extrasService,
      jellyfinNotifier: jellyfinNotifier,
      keigoSubClient: keigoSubClient,
      webhookDispatcher: webhookDispatcher,
    );

    final jobWorker = JobWorker(
      database: effectiveDatabase,
      dataDirectory: dataDirectory,
      extensionService: extensionService,
      runnerClient: runnerClient,
      providerSession: providerSession,
      asmrImporter: asmrImporter,
      webhookDispatcher: webhookDispatcher,
      prowlarrClient: prowlarrClient,
      sabnzbdClient: sabnzbdClient,
      qbittorrentClient: qbittorrentClient,
      remotePathMapper: remotePathMapper,
      redactor: effectiveRedactor,
      logger: effectiveLogger,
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

    registerSystemDocsRoutes(
      registry: registry,
      config: config,
      fulfillmentService: fulfillmentService,
      openApiYamlOverride: openApiYamlOverride,
      openApiSpecPath: openApiSpecPath,
    );
    registerAuthRoutes(registry, authService);
    registerFulfillmentRoutes(
      registry: registry,
      database: effectiveDatabase,
      fulfillmentService: fulfillmentService,
      coverCacheService: coverCacheService,
      extrasService: extrasService,
      providerSession: providerSession,
      asmrImporter: asmrImporter,
    );
    registerExtensionAndSettingsRoutes(
      registry: registry,
      database: effectiveDatabase,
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

    return PhonarrApp._(
      config: config,
      database: effectiveDatabase,
      redactor: effectiveRedactor,
      authService: authService,
      extensionService: extensionService,
      runnerClient: runnerClient,
      providerSession: providerSession,
      coverCacheService: coverCacheService,
      audioProcessor: audioProcessor,
      asmrImporter: asmrImporter,
      extrasService: extrasService,
      jellyfinNotifier: jellyfinNotifier,
      keigoSubClient: keigoSubClient,
      webhookDispatcher: webhookDispatcher,
      prowlarrClient: prowlarrClient,
      sabnzbdClient: sabnzbdClient,
      qbittorrentClient: qbittorrentClient,
      fulfillmentService: fulfillmentService,
      jobWorker: jobWorker,
      registeredRoutes: registry.routes,
      handler: handler,
      ownedHttpClients: ownedHttpClients,
    );
  }

  final PhonarrConfig config;
  final PhonarrDatabase database;
  final SecretRedactor redactor;
  final AuthService authService;
  final ExtensionService extensionService;
  final RunnerRpcClient runnerClient;
  final ProviderSession providerSession;
  final CoverCacheService coverCacheService;
  final AudioProcessor audioProcessor;
  final AsmrImporter asmrImporter;
  final ExtrasService extrasService;
  final JellyfinNotifier jellyfinNotifier;
  final KeigoSubClient keigoSubClient;
  final WebhookDispatcher webhookDispatcher;
  final ProwlarrClient? prowlarrClient;
  final SabnzbdClient? sabnzbdClient;
  final QbittorrentClient? qbittorrentClient;
  final FulfillmentService fulfillmentService;
  final JobWorker jobWorker;
  final List<RegisteredRoute> registeredRoutes;
  final shelf.Handler handler;
  final List<http.Client> _ownedHttpClients;

  /// Stops background workers and closes database/HTTP resources.
  Future<void> close() async {
    await jobWorker.stop();
    jellyfinNotifier.dispose();
    keigoSubClient.close();
    runnerClient.close();
    webhookDispatcher.close();
    prowlarrClient?.close();
    sabnzbdClient?.close();
    qbittorrentClient?.close();
    extensionService.close();
    coverCacheService.close();
    for (final client in _ownedHttpClients) {
      client.close();
    }
    database.close();
  }
}
