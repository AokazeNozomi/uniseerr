import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../errors/domain_errors.dart';

/// Default upper bound for captured subprocess stdout/stderr output (16 MiB).
const int defaultMaxCommandOutputBytes = 16 * 1024 * 1024;

final Map<String, Future<String?>> _executableCache =
    <String, Future<String?>>{};

/// Returns the path of the first executable in [candidates] found on `PATH`,
/// caching lookup results for the lifetime of the process.
Future<String?> findExecutable(List<String> candidates) async {
  for (final candidate in candidates) {
    final resolved = await _resolveExecutable(candidate);
    if (resolved != null) {
      return resolved;
    }
  }
  return null;
}

Future<String?> _resolveExecutable(String candidate) {
  final cached = _executableCache[candidate];
  if (cached != null) {
    return cached;
  }
  final lookupCommand = Platform.isWindows ? 'where' : 'which';
  final future = () async {
    try {
      final result = await Process.run(lookupCommand, <String>[candidate]);
      if (result.exitCode == 0) {
        final firstLine = (result.stdout as String)
            .split(RegExp(r'\r?\n'))
            .map((line) => line.trim())
            .firstWhere((line) => line.isNotEmpty, orElse: () => '');
        if (firstLine.isNotEmpty) {
          return firstLine;
        }
      }
    } on ProcessException {
      return null;
    }
    return null;
  }();
  _executableCache[candidate] = future;
  return future;
}

/// Runs a subprocess with stdin closed, malformed-tolerant UTF-8 decoding,
/// bounded output capture, stream error handling, and timeout termination.
Future<String> runCommandWithTimeout(
  String executable,
  List<String> arguments, {
  required Duration timeout,
  required String operation,
  int maxOutputBytes = defaultMaxCommandOutputBytes,
}) async {
  final process = await Process.start(executable, arguments);
  // Close stdin immediately so tools like bsdtar/7zz cannot block waiting
  // for interactive password prompts on encrypted archives.
  unawaited(process.stdin.close().catchError((Object _) {}));
  final stdoutBytes = BytesBuilder(copy: false);
  final stderrBytes = BytesBuilder(copy: false);
  final stdoutDone = Completer<void>();
  final stderrDone = Completer<void>();

  var stdoutLength = 0;
  var stderrLength = 0;
  UpstreamError? overflowError;
  Object? streamError;

  late final StreamSubscription<List<int>> stdoutSubscription;
  late final StreamSubscription<List<int>> stderrSubscription;

  void handleOverflow(String streamName, Completer<void> doneCompleter) {
    overflowError ??= UpstreamError(
      'Command $streamName exceeded $maxOutputBytes bytes during $operation.',
    );
    process.kill(ProcessSignal.sigkill);
    if (!doneCompleter.isCompleted) {
      doneCompleter.complete();
    }
  }

  stdoutSubscription = process.stdout.listen(
    (chunk) {
      if (stdoutDone.isCompleted) {
        return;
      }
      stdoutLength += chunk.length;
      if (stdoutLength > maxOutputBytes) {
        handleOverflow('stdout', stdoutDone);
        unawaited(stdoutSubscription.cancel());
        return;
      }
      stdoutBytes.add(chunk);
    },
    onError: (Object error) {
      streamError ??= error;
      if (!stdoutDone.isCompleted) {
        stdoutDone.complete();
      }
    },
    onDone: () {
      if (!stdoutDone.isCompleted) {
        stdoutDone.complete();
      }
    },
    cancelOnError: true,
  );

  stderrSubscription = process.stderr.listen(
    (chunk) {
      if (stderrDone.isCompleted) {
        return;
      }
      stderrLength += chunk.length;
      if (stderrLength > maxOutputBytes) {
        handleOverflow('stderr', stderrDone);
        unawaited(stderrSubscription.cancel());
        return;
      }
      stderrBytes.add(chunk);
    },
    onError: (Object error) {
      streamError ??= error;
      if (!stderrDone.isCompleted) {
        stderrDone.complete();
      }
    },
    onDone: () {
      if (!stderrDone.isCompleted) {
        stderrDone.complete();
      }
    },
    cancelOnError: true,
  );

  final deadline = DateTime.now().add(timeout);
  try {
    final exitCode = await process.exitCode.timeout(
      timeout,
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        throw UpstreamError('Timed out during $operation.');
      },
    );
    if (overflowError != null) {
      throw overflowError!;
    }
    if (!stdoutDone.isCompleted || !stderrDone.isCompleted) {
      final drainRemaining = deadline.difference(DateTime.now());
      if (drainRemaining <= Duration.zero) {
        process.kill(ProcessSignal.sigkill);
        throw UpstreamError('Timed out draining output during $operation.');
      }
      await Future.wait(<Future<void>>[
        stdoutDone.future,
        stderrDone.future,
      ]).timeout(
        drainRemaining,
        onTimeout: () {
          process.kill(ProcessSignal.sigkill);
          throw UpstreamError('Timed out draining output during $operation.');
        },
      );
    }
    if (overflowError != null) {
      throw overflowError!;
    }
    if (streamError != null) {
      throw UpstreamError(
        'Failed reading output during $operation: $streamError',
      );
    }
    const decoder = Utf8Decoder(allowMalformed: true);
    if (exitCode != 0) {
      final details = decoder.convert(stderrBytes.takeBytes()).trim();
      throw UpstreamError(
        details.isEmpty
            ? 'Failed during $operation (exit code $exitCode).'
            : 'Failed during $operation: $details',
      );
    }
    return decoder.convert(stdoutBytes.takeBytes());
  } catch (_) {
    process.kill(ProcessSignal.sigkill);
    rethrow;
  } finally {
    await Future.wait(<Future<void>>[
      stdoutSubscription.cancel(),
      stderrSubscription.cancel(),
    ]);
  }
}

/// Runs synchronous [action] in a worker isolate killed immediately on
/// [timeout].
Future<void> runInKillableIsolate(
  void Function() action, {
  required Duration timeout,
  required String timeoutMessage,
}) async {
  final resultPort = ReceivePort();
  final completer = Completer<void>();
  Isolate? spawned;
  Timer? timer;

  void finishError(Object error) {
    if (!completer.isCompleted) {
      completer.completeError(error);
    }
  }

  resultPort.listen((Object? message) {
    if (message == null) {
      finishError(
        const UpstreamError('Archive worker isolate exited unexpectedly.'),
      );
      return;
    }
    if (message is List && message.isNotEmpty) {
      final tag = message.first;
      if (tag == 'ok') {
        if (!completer.isCompleted) {
          completer.complete();
        }
        return;
      }
      if (tag == 'err' && message.length >= 2) {
        finishError(
          message[1] as Object? ??
              const UpstreamError('Archive worker isolate failed.'),
        );
        return;
      }
      if (tag is String) {
        finishError(UpstreamError(tag));
        return;
      }
    }
    finishError(
      const UpstreamError('Unexpected message from archive worker isolate.'),
    );
  });

  try {
    spawned = await Isolate.spawn<(SendPort, void Function())>(
      _isolateWorkerEntrypoint,
      (resultPort.sendPort, action),
      onExit: resultPort.sendPort,
      onError: resultPort.sendPort,
      errorsAreFatal: true,
    );
    timer = Timer(timeout, () {
      spawned?.kill(priority: Isolate.immediate);
      finishError(UpstreamError(timeoutMessage));
    });
    await completer.future;
  } finally {
    timer?.cancel();
    spawned?.kill(priority: Isolate.immediate);
    resultPort.close();
  }
}

void _isolateWorkerEntrypoint((SendPort, void Function()) payload) {
  final (sendPort, action) = payload;
  try {
    action();
    sendPort.send(const <Object?>['ok']);
  } on Object catch (error) {
    try {
      sendPort.send(<Object?>['err', error]);
    } on ArgumentError {
      sendPort.send(<Object?>['err', UpstreamError(error.toString())]);
    }
  }
}
