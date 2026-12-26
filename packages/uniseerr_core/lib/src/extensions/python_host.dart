import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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
  static int _startingCount = 0;
  static const int _maxMessageBytes = 32 * 1024 * 1024;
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
      if (existing._pending.isEmpty && _startingCount == 0) {
        existing._stop();
      } else {
        throw _failure;
      }
    }
    _startingCount++;
    final PythonHost host;
    final future = _instance ??= _start(directory);
    _instanceDirectory ??= targetDir;
    try {
      host = await future;
      if (host._closed) {
        throw _failure;
      }
      return await host._invoke(
        id,
        plan,
        request,
        privateInput,
        receiveSession,
      );
    } catch (error) {
      if (identical(future, _instance) && error is! DomainError) {
        _instance = null;
        _instanceDirectory = null;
        throw _failure;
      }
      rethrow;
    } finally {
      _startingCount--;
    }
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
    _listenBoundedStdout();
  }

  void _listenBoundedStdout() {
    final lineBuffer = BytesBuilder(copy: false);
    _process.stdout.listen(
      (chunk) {
        var start = 0;
        for (var index = 0; index < chunk.length; index++) {
          if (chunk[index] == 0x0A) {
            final sliceLength = index - start;
            if (lineBuffer.length + sliceLength > _maxMessageBytes) {
              _stop();
              return;
            }
            if (sliceLength > 0) {
              lineBuffer.add(chunk.sublist(start, index));
            }
            final bytes = lineBuffer.takeBytes();
            start = index + 1;
            _handleLine(bytes);
            if (_closed) return;
          }
        }
        if (start < chunk.length) {
          final tailLength = chunk.length - start;
          if (lineBuffer.length + tailLength > _maxMessageBytes) {
            _stop();
            return;
          }
          lineBuffer.add(chunk.sublist(start));
        }
      },
      onDone: () {
        if (lineBuffer.length > 0 && !_closed) {
          _handleLine(lineBuffer.takeBytes());
        }
        _stop();
      },
      onError: (Object _) => _stop(),
    );
  }

  void _handleLine(List<int> bytes) {
    try {
      final line = utf8.decode(bytes);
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
  }

  final Process _process;
  final _pending = <int, _Call>{};
  int _next = 0;
  Timer? _idle;
  Timer? _killTimer;
  bool _closed = false;

  void _writeStdinLine(String message) {
    if (_closed) return;
    if (utf8.encode(message).length >= _maxMessageBytes) {
      throw const ValidationError('Provider message too large.');
    }
    try {
      _process.stdin.writeln(message);
    } catch (_) {
      _stop();
    }
  }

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
      if (utf8.encode(message).length >= _maxMessageBytes) {
        throw const ValidationError('Provider input too large.');
      }
      _writeStdinLine(message);
      return await result.future.timeout(
        const {'transfer', 'download'}.contains(plan['operation'])
            ? const Duration(hours: 2)
            : const Duration(minutes: 2),
        onTimeout: () {
          _writeStdinLine(jsonEncode({'id': id, 'cancel': true}));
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
      if (!_closed && _pending.containsKey(id)) {
        final encoded = jsonEncode({'id': id, 'response': response});
        if (utf8.encode(encoded).length >= _maxMessageBytes) {
          throw const ValidationError('Provider response too large.');
        }
        _writeStdinLine(encoded);
      }
    } catch (error) {
      if (_closed || !_pending.containsKey(id) || call.result.isCompleted) {
        return;
      }
      call.result.completeError(error);
      _writeStdinLine(jsonEncode({'id': id, 'cancel': true}));
    }
  }

  void _stop() {
    if (_closed) return;
    _closed = true;
    _instance = null;
    _instanceDirectory = null;
    _idle?.cancel();
    final calls = _pending.values.toList(growable: false);
    _pending.clear();
    try {
      unawaited(_process.stdin.close().catchError((Object _) {}));
    } catch (_) {
      // Best-effort stdin close.
    }
    _process.kill();
    _killTimer = Timer(const Duration(seconds: 3), () {
      _process.kill(ProcessSignal.sigkill);
    });
    unawaited(
      _process.exitCode.then((_) {
        _killTimer?.cancel();
      }),
    );
    for (final call in calls) {
      if (!call.result.isCompleted) call.result.completeError(_failure);
    }
  }
}
