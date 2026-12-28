import 'dart:async';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:uniseerr/uniseerr.dart';

Future<void> main() async {
  final environment = Map<String, String>.from(Platform.environment);
  if ((environment['BIND_HOST'] ?? '').trim().isEmpty &&
      (environment['HOST'] ?? '').trim().isNotEmpty) {
    environment['BIND_HOST'] = environment['HOST']!;
  }
  if ((environment['PUBLIC_BASE_URL'] ?? '').trim().isEmpty &&
      (environment['PUBLIC_URL'] ?? '').trim().isNotEmpty) {
    environment['PUBLIC_BASE_URL'] = environment['PUBLIC_URL']!;
  }

  final config = UniseerrConfig.fromEnvironment(environment);
  final openApiPath = (environment['OPENAPI_PATH'] ?? '').trim().isNotEmpty
      ? environment['OPENAPI_PATH']!.trim()
      : 'docs/api/openapi.yaml';

  Logger.root.level = _parseLogLevel(environment['LOG_LEVEL']);
  final logger = Logger('uniseerr');
  final app = UniseerrApp.create(
    config: config,
    openApiPath: openApiPath,
    allowLocalFallback: config.oidcAllowLocalFallback,
    logger: logger,
  );

  Logger.root.onRecord.listen((record) {
    final safeMessage = app.redactor.redactString(record.message);
    final buffer = StringBuffer()
      ..write(
        '${record.time.toUtc().toIso8601String()} [${record.level.name}] ',
      )
      ..write('${record.loggerName}: $safeMessage');
    if (record.error != null) {
      buffer.write(
        ' error=${app.redactor.redactString(record.error.toString())}',
      );
    }
    stdout.writeln(buffer.toString());
    if (record.level >= Level.SEVERE && record.stackTrace != null) {
      stdout.writeln(app.redactor.redactString(record.stackTrace.toString()));
    }
  });

  if (config.trustedProxies.invalidEntries.isNotEmpty) {
    logger.warning(
      'TRUSTED_PROXIES contains ${config.trustedProxies.invalidEntries.length} '
      'invalid entries that will be ignored: '
      '${config.trustedProxies.invalidEntries.join(', ')}',
    );
  }
  if (config.authMode == AuthMode.external &&
      !config.trustedProxies.isConfigured) {
    logger.warning(
      'AUTH_MODE=external is active but TRUSTED_PROXIES is empty; '
      'all proxy authentication headers will be rejected (fail closed).',
    );
  }

  final server = await shelf_io.serve(
    app.handler,
    config.bindHost,
    config.port,
  );
  server.autoCompress = true;
  app.portalScheduler.start();
  logger.info(
    'UniSeerr listening on http://${server.address.host}:${server.port} '
    '(authMode=${config.authMode.wireValue}, allowAdult=${config.allowAdultContent}, '
    'syncInterval=${config.librarySyncIntervalMinutes}m, '
    'pollInterval=${config.requestPollIntervalSeconds}s, '
    'watchInterval=${config.watchRuleIntervalMinutes}m)',
  );

  var shuttingDown = false;
  Future<void> shutdown(ProcessSignal signal) async {
    if (shuttingDown) {
      return;
    }
    shuttingDown = true;
    logger.info('Received ${signal.name}, shutting down gracefully.');
    await server.close(force: false);
    await app.portalScheduler.stop();
    app.close();
    exit(0);
  }

  ProcessSignal.sigint.watch().listen((signal) {
    unawaited(shutdown(signal));
  });
  if (!Platform.isWindows) {
    ProcessSignal.sigterm.watch().listen((signal) {
      unawaited(shutdown(signal));
    });
  }
}

Level _parseLogLevel(String? rawLevel) {
  return switch (rawLevel?.trim().toLowerCase()) {
    'fine' || 'debug' => Level.FINE,
    'warning' || 'warn' => Level.WARNING,
    'severe' || 'error' => Level.SEVERE,
    _ => Level.INFO,
  };
}
