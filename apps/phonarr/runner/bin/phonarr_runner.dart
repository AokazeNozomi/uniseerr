import 'dart:async';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:phonarr_runner/phonarr_runner.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

Future<void> main() async {
  Logger.root.level = Level.INFO;
  final redactor = SecretRedactor();
  final logger = Logger('phonarr_runner');
  Logger.root.onRecord.listen((record) {
    final safeMessage = redactor.redactString(record.message);
    final errorSuffix = record.error == null
        ? ''
        : ' (${redactor.redactString(record.error.toString())})';
    stderr.writeln(
      '${record.time.toUtc().toIso8601String()} '
      '[${record.level.name}] ${record.loggerName}: $safeMessage$errorSuffix',
    );
  });

  final environment = Platform.environment;
  final runnerToken = environment['RUNNER_TOKEN']?.trim() ?? '';
  if (runnerToken.isEmpty) {
    stderr.writeln('ERROR: RUNNER_TOKEN environment variable is required.');
    exitCode = 1;
    return;
  }
  redactor.register(runnerToken);

  final bindHost = _nonEmptyOrDefault(
    environment['RUNNER_BIND_HOST'],
    '0.0.0.0',
  );
  final portText = _nonEmptyOrDefault(environment['RUNNER_PORT'], '8091');
  final port = int.tryParse(portText);
  if (port == null || port < 1 || port > 65535) {
    stderr.writeln('ERROR: RUNNER_PORT must be a valid TCP port (1-65535).');
    exitCode = 1;
    return;
  }

  final stageDirectoryPath = _nonEmptyOrDefault(
    environment['RUNNER_STAGE_DIR'],
    '/tmp/phonarr-runner',
  );
  final rawJpProxyUrl = environment['JP_PROXY_URL']?.trim();
  Uri? jpProxyUri;
  if (rawJpProxyUrl != null && rawJpProxyUrl.isNotEmpty) {
    redactor.registerUrl(rawJpProxyUrl);
    try {
      jpProxyUri = validateProxyUri(rawJpProxyUrl);
    } on DomainError catch (error) {
      stderr.writeln('ERROR: ${redactor.redactString(error.message)}');
      exitCode = 1;
      return;
    }
  }

  final httpExecutor = OutboundHttpExecutor(
    jpProxyUri: jpProxyUri,
    redactor: redactor,
  );
  final stageStore = ArtifactStageStore(
    stageDirectory: Directory(stageDirectoryPath),
  );
  final purgedCount = await stageStore.purgeAll();
  if (purgedCount > 0) {
    logger.info(
      'Purged $purgedCount stale entry/entries from stage directory.',
    );
  }
  final extensionRuntime = PxExtensionRuntime(
    httpExecutor: httpExecutor,
    redactor: redactor,
  );
  final mediaFetcher = RunnerMediaFetcher(
    httpExecutor: httpExecutor,
    maxAllowedBytes: RunnerRpcServer.defaultMaxMediaFetchBytes,
  );
  final rpcServer = RunnerRpcServer(
    runnerToken: runnerToken,
    stageStore: stageStore,
    extensionRuntime: extensionRuntime,
    mediaFetcher: mediaFetcher,
    redactor: redactor,
    logger: logger,
  );

  final server = await rpcServer.start(bindHost: bindHost, port: port);
  logger.info(
    'phonarr_runner listening on ${server.address.host}:${server.port}',
  );

  final shutdownCompleter = Completer<void>();
  final subscriptions = <StreamSubscription<ProcessSignal>>[];

  void requestShutdown(ProcessSignal signal) {
    if (!shutdownCompleter.isCompleted) {
      logger.info('Received ${signal.toString()}, shutting down.');
      shutdownCompleter.complete();
    }
  }

  subscriptions.add(ProcessSignal.sigint.watch().listen(requestShutdown));
  if (!Platform.isWindows) {
    subscriptions.add(ProcessSignal.sigterm.watch().listen(requestShutdown));
  }

  await shutdownCompleter.future;

  for (final subscription in subscriptions) {
    await subscription.cancel();
  }
  await rpcServer.close();
  extensionRuntime.clearAllCookies();
  httpExecutor.close();
}

String _nonEmptyOrDefault(String? rawValue, String fallback) {
  final trimmed = rawValue?.trim();
  return (trimmed == null || trimmed.isEmpty) ? fallback : trimmed;
}
