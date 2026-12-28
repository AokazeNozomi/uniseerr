import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import 'package:phonarr/phonarr.dart';
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Shared test harness wiring an in-memory [PhonarrDatabase],
/// [LibraryPromotionService], [ExtensionService], and [JobWorker].
final class JobWorkerHarness {
  JobWorkerHarness._({
    required this.tempDir,
    required this.database,
    required this.dataDirectory,
    required this.asmrDirectory,
    required this.extensionsDirectory,
    required this.redactor,
    required this.runnerClient,
    required this.extensionService,
    required this.jellyfinNotifier,
    required this.keigoSubClient,
    required this.webhookDispatcher,
    required this.asmrImporter,
    required this.libraryPromotionService,
  });

  factory JobWorkerHarness.create({
    required Directory tempDir,
    String name = 'worker',
    PhonarrDatabase? database,
    SecretRedactor? redactor,
    http.Client? runnerHttpClient,
    http.Client? extensionHttpClient,
    http.Client? webhookHttpClient,
    String? webhookUrl,
    String? webhookSecret,
    CommandRunner? commandRunner,
    Logger? logger,
  }) {
    final db = database ?? PhonarrDatabase.inMemory();
    if (database == null) {
      addTearDown(db.close);
    }
    final effectiveRedactor = redactor ?? SecretRedactor();
    final dataDirectory = Directory(path.join(tempDir.path, '${name}_data'));
    final asmrDirectory = Directory(path.join(tempDir.path, '${name}_asmr'));
    final extensionsDirectory = Directory(
      path.join(tempDir.path, '${name}_ext'),
    );

    final runnerClient = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8091',
      token: 'runner-token',
      httpClient:
          runnerHttpClient ?? MockClient((_) async => http.Response('{}', 200)),
      redactor: effectiveRedactor,
    );
    addTearDown(runnerClient.close);

    final extensionService = ExtensionService(
      database: db,
      extensionsDirectory: extensionsDirectory,
      runnerClient: runnerClient,
      publicHttpClient:
          extensionHttpClient ??
          MockClient((_) async => http.Response('{}', 200)),
      secretRedactor: effectiveRedactor,
    );
    addTearDown(extensionService.close);

    final jellyfinNotifier = JellyfinNotifier(baseUrl: null, apiKey: null);
    addTearDown(jellyfinNotifier.dispose);

    final keigoSubClient = KeigoSubClient(baseUrl: null, apiKey: null);
    addTearDown(keigoSubClient.close);

    final webhookDispatcher = WebhookDispatcher(
      webhookUrl: webhookUrl,
      webhookSecret: webhookSecret,
      instanceId: 'phonarr',
      httpClient: webhookHttpClient,
      redactor: effectiveRedactor,
    );
    addTearDown(webhookDispatcher.close);

    final asmrImporter = AsmrImporter(
      asmrDirectory: asmrDirectory,
      audioProcessor: AudioProcessor(
        commandRunner:
            commandRunner ??
            (executable, arguments) async {
              if (executable == 'ffmpeg') {
                await File(arguments.last).writeAsBytes(<int>[1, 2, 3]);
              }
              return ProcessResult(0, 0, '', '');
            },
      ),
    );

    final libraryPromotionService = LibraryPromotionService(
      database: db,
      asmrImporter: asmrImporter,
      jellyfinNotifier: jellyfinNotifier,
      keigoSubClient: keigoSubClient,
      logger: logger,
    );

    return JobWorkerHarness._(
      tempDir: tempDir,
      database: db,
      dataDirectory: dataDirectory,
      asmrDirectory: asmrDirectory,
      extensionsDirectory: extensionsDirectory,
      redactor: effectiveRedactor,
      runnerClient: runnerClient,
      extensionService: extensionService,
      jellyfinNotifier: jellyfinNotifier,
      keigoSubClient: keigoSubClient,
      webhookDispatcher: webhookDispatcher,
      asmrImporter: asmrImporter,
      libraryPromotionService: libraryPromotionService,
    );
  }

  final Directory tempDir;
  final PhonarrDatabase database;
  final Directory dataDirectory;
  final Directory asmrDirectory;
  final Directory extensionsDirectory;
  final SecretRedactor redactor;
  final RunnerRpcClient runnerClient;
  final ExtensionService extensionService;
  final JellyfinNotifier jellyfinNotifier;
  final KeigoSubClient keigoSubClient;
  final WebhookDispatcher webhookDispatcher;
  final AsmrImporter asmrImporter;
  final LibraryPromotionService libraryPromotionService;

  JobWorker buildWorker({
    ProwlarrClient? prowlarrClient,
    SabnzbdClient? sabnzbdClient,
    QbittorrentClient? qbittorrentClient,
    RemotePathMapper? remotePathMapper,
    ArchiveQuotas archiveQuotas = const ArchiveQuotas(),
    int maxArchiveCount = JobWorker.defaultMaxArchiveCount,
    int maxConcurrentDownloads = 2,
    int maxConcurrentTranscodes = 2,
    int? maxInFlightJobs,
    Duration pollInterval = const Duration(seconds: 2),
    Duration downloadPollDelay = Duration.zero,
    int maxDownloadBytes = JobWorker.defaultMaxDownloadBytes,
    int maxPlanEntries = JobWorker.defaultMaxPlanEntries,
    int maxTotalDownloadBytes = JobWorker.defaultMaxTotalDownloadBytes,
    int maxPollAttempts = JobWorker.defaultMaxPollAttempts,
    Logger? logger,
  }) => JobWorker(
    database: database,
    dataDirectory: dataDirectory,
    extensionService: extensionService,
    runnerClient: runnerClient,
    libraryPromotionService: libraryPromotionService,
    webhookDispatcher: webhookDispatcher,
    prowlarrClient: prowlarrClient,
    sabnzbdClient: sabnzbdClient,
    qbittorrentClient: qbittorrentClient,
    remotePathMapper: remotePathMapper,
    archiveQuotas: archiveQuotas,
    maxArchiveCount: maxArchiveCount,
    maxConcurrentDownloads: maxConcurrentDownloads,
    maxConcurrentTranscodes: maxConcurrentTranscodes,
    maxInFlightJobs: maxInFlightJobs,
    pollInterval: pollInterval,
    downloadPollDelay: downloadPollDelay,
    maxDownloadBytes: maxDownloadBytes,
    maxPlanEntries: maxPlanEntries,
    maxTotalDownloadBytes: maxTotalDownloadBytes,
    maxPollAttempts: maxPollAttempts,
    redactor: redactor,
    logger: logger,
  );

  void insertRequest({
    required String remoteRequestId,
    String providerId = 'retail',
    required String externalId,
    String? title,
    String status = 'queued',
    double progressPercent = 0,
    String? stage,
    String? error,
    String? downloadId,
    DateTime? timestamp,
  }) {
    final now = formatSqliteUtcTimestamp(
      timestamp ?? DateTime.utc(2026, 12, 1, 0, 0, 0),
    );
    database.requests.insert(
      FulfillmentRequestRecord(
        remoteRequestId: remoteRequestId,
        providerId: providerId,
        externalId: externalId,
        title: title ?? remoteRequestId,
        requestedBy: 'tester',
        status: status,
        progressPercent: progressPercent,
        stage: stage ?? status,
        error: error,
        downloadId: downloadId,
        isAdult: false,
        createdAt: now,
        updatedAt: now,
      ),
    );
  }
}
