import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../errors/domain_errors.dart';

typedef AdapterMessage = Map<String, Object?>;
typedef _Call = ({
  Completer<AdapterMessage> result,
  Future<AdapterMessage> Function(AdapterMessage) request,
});

/// One shared process for trusted distribution adapters. Each call owns its credentials and network policy.
final class PythonHost {
  static final executable =
      Platform.environment['PROVIDER_PYTHON'] ??
      (Platform.isWindows ? 'python.exe' : 'python3');
  static Future<PythonHost>? _instance;
  static const _failure = UpstreamError(
    'Python provider failed. Check the provider runtime and installed dependencies.',
  );

  static Future<AdapterMessage> invoke(
    Directory directory,
    String id,
    AdapterMessage plan,
    Future<AdapterMessage> Function(AdapterMessage) request,
  ) async {
    final future = _instance ??= _start(directory);
    final PythonHost host;
    try {
      host = await future;
    } catch (_) {
      if (identical(future, _instance)) _instance = null;
      throw _failure;
    }
    return host._invoke(id, plan, request);
  }

  static Future<PythonHost> _start(Directory directory) async {
    final process = await Process.start(
      executable,
      ['-I', '-B', '-u', directory.uri.resolve('worker.py').toFilePath()],
      includeParentEnvironment: false,
      environment: {
        for (final name in ['SystemRoot', 'WINDIR', 'TEMP', 'TMP', 'LANG'])
          if (Platform.environment[name] case final String value) name: value,
      },
    );
    return PythonHost._(process);
  }

  PythonHost._(this._process) {
    unawaited(_process.stderr.drain<void>());
    unawaited(_process.stdin.done.catchError((Object _) => _stop()));
    _process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            try {
              final data = jsonDecode(line) as AdapterMessage;
              final id = data['id']! as int;
              final call = _pending[id];
              if (call == null || call.result.isCompleted) return;
              if (data['request'] case final AdapterMessage plan) {
                unawaited(_respond(id, call, plan));
              } else if (data['result'] case final AdapterMessage result) {
                call.result.complete(result);
              } else {
                call.result.completeError(switch (data['error']) {
                  'browser' => const ForbiddenError(
                    'Provider requires browser verification.',
                    code: 'provider_browser_required',
                  ),
                  'unauthorized' => const UnauthorizedError(
                    'Provider session rejected.',
                  ),
                  _ => _failure,
                });
              }
            } catch (_) {
              _stop();
            }
          },
          onDone: _stop,
          onError: (Object _) => _stop(),
        );
  }

  final Process _process;
  final _pending = <int, _Call>{};
  int _next = 0;
  Timer? _idle;
  bool _closed = false;

  Future<AdapterMessage> _invoke(
    String provider,
    AdapterMessage plan,
    Future<AdapterMessage> Function(AdapterMessage) request,
  ) async {
    if (_closed || _pending.length >= 64) throw _failure;
    _idle?.cancel();
    final id = ++_next;
    final result = Completer<AdapterMessage>();
    _pending[id] = (result: result, request: request);
    try {
      _process.stdin.writeln(
        jsonEncode({'id': id, 'provider': provider, 'plan': plan}),
      );
      return await result.future.timeout(
        plan['operation'] == 'transfer'
            ? const Duration(hours: 2)
            : const Duration(minutes: 2),
        onTimeout: () {
          _process.stdin.writeln(jsonEncode({'id': id, 'cancel': true}));
          throw _failure;
        },
      );
    } finally {
      _pending.remove(id);
      if (!_closed && _pending.isEmpty) {
        _idle = Timer(const Duration(seconds: 15), _stop);
      }
    }
  }

  Future<void> _respond(int id, _Call call, AdapterMessage plan) async {
    try {
      final response = await call.request(plan);
      if (_pending.containsKey(id)) {
        _process.stdin.writeln(jsonEncode({'id': id, 'response': response}));
      }
    } catch (error) {
      if (!_pending.containsKey(id) || call.result.isCompleted) return;
      call.result.completeError(error);
      _process.stdin.writeln(jsonEncode({'id': id, 'cancel': true}));
    }
  }

  void _stop() {
    if (_closed) return;
    _closed = true;
    _instance = null;
    _idle?.cancel();
    _process.kill();
    for (final call in _pending.values) {
      if (!call.result.isCompleted) call.result.completeError(_failure);
    }
  }
}
