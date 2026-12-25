import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../errors/domain_errors.dart';

typedef AdapterMessage = Map<String, Object?>;
typedef _Call = ({
  Completer<AdapterMessage> result,
  void Function(List<Object?>)? receiveSession,
  Future<AdapterMessage> Function(AdapterMessage) request,
});

/// One shared process for trusted distribution adapters. Each call owns its credentials and network policy.
final class PythonHost {
  static final executable =
      Platform.environment['PROVIDER_PYTHON'] ??
      (Platform.isWindows ? 'python.exe' : 'python3');
  static Future<PythonHost>? _instance;
  static String? _instanceDirectory;
  static const _failure = UpstreamError(
    'Python provider failed. Check the provider runtime and installed dependencies.',
  );

  static Future<AdapterMessage> invoke(
    Directory directory,
    String id,
    AdapterMessage plan,
    Future<AdapterMessage> Function(AdapterMessage) request, {
    AdapterMessage? privateInput,
    void Function(List<Object?>)? receiveSession,
  }) async {
    final targetDir = directory.absolute.path;
    final current = _instance;
    if (current != null && _instanceDirectory != targetDir) {
      final existing = await current.catchError((Object _) => throw _failure);
      if (existing._pending.isEmpty) {
        existing._stop();
      } else {
        throw _failure;
      }
    }
    final future = _instance ??= _start(directory);
    _instanceDirectory ??= targetDir;
    final PythonHost host;
    try {
      host = await future;
    } catch (_) {
      if (identical(future, _instance)) {
        _instance = null;
        _instanceDirectory = null;
      }
      throw _failure;
    }
    return host._invoke(id, plan, request, privateInput, receiveSession);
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
                if (data['session'] case final List<Object?> session) {
                  call.receiveSession?.call(session);
                }
                call.result.complete(result);
              } else {
                call.result.completeError(switch (data['error']) {
                  'credentials' => const ValidationError(
                    'Sign-in failed or additional verification is required.',
                    code: 'provider_login_incomplete',
                  ),
                  'session' => const ForbiddenError(
                    'The provider could not verify purchase access.',
                    code: 'provider_session_rejected',
                  ),
                  'redirect' => const UpstreamError(
                    'The provider returned a redirect that is not permitted.',
                    code: 'provider_redirect_denied',
                  ),
                  'login_form' => const UpstreamError(
                    'The provider sign-in form could not be read.',
                    code: 'provider_login_form_unavailable',
                  ),
                  'rate_limited' => const RateLimitError(
                    'The provider is limiting requests. Try again later.',
                    code: 'provider_rate_limited',
                  ),
                  'unavailable' => const ServiceUnavailableError(
                    'Provider operation unavailable.',
                  ),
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
    AdapterMessage? privateInput,
    void Function(List<Object?>)? receiveSession,
  ) async {
    if (_closed || _pending.length >= 64) throw _failure;
    _idle?.cancel();
    final id = ++_next;
    final result = Completer<AdapterMessage>();
    _pending[id] = (
      result: result,
      request: request,
      receiveSession: receiveSession,
    );
    try {
      final message = jsonEncode({
        'id': id,
        'provider': provider,
        'plan': plan,
        'private': ?privateInput,
      });
      if (utf8.encode(message).length >= 32 * 1024 * 1024) {
        throw const ValidationError('Provider input too large.');
      }
      _process.stdin.writeln(message);
      return await result.future.timeout(
        const {'transfer', 'download'}.contains(plan['operation'])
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
    _instanceDirectory = null;
    _idle?.cancel();
    _process.kill();
    for (final call in _pending.values) {
      if (!call.result.isCompleted) call.result.completeError(_failure);
    }
  }
}
