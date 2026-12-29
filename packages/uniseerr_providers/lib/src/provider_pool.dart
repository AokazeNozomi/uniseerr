import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:meta/meta.dart';
import 'package:quickjs/quickjs.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Hashing an ID keeps every QuickJS handle on the isolate that created it.
/// Only synchronous generator steps enter the queue. HTTP stays on the caller.
final class ProviderPool {
  ProviderPool({
    int workers = 4,
    this.idle = const Duration(minutes: 5),
    int maxInactiveEngines = 4,
  }) : _maxInactiveEngines = RangeError.checkValueInInterval(
         maxInactiveEngines,
         1,
         256,
       ),
       _workers = List.filled(
         RangeError.checkValueInInterval(workers, 1, 64),
         null,
       );
  final Duration idle;
  final int _maxInactiveEngines;
  final List<_Worker?> _workers;
  int _sequence = 0;
  bool _closed = false;

  /// Whether [close] has been called on this pool.
  bool get isClosed => _closed;

  Future<Map<String, Object?>> invoke(
    String id,
    String source,
    String operation,
    Map<String, Object?> input, {
    Future<Map<String, Object?>> Function(Map<String, Object?>)? request,
  }) async {
    if (_closed) {
      throw StateError('ProviderPool is closed.');
    }
    final start = (id, source, jsonEncode([operation, input]));
    final index = id.hashCode % _workers.length;
    final worker = _workers[index] ??= _Worker(idle, _maxInactiveEngines, () {
      _workers[index] = null;
    });
    final call = ++_sequence;
    final failure = UpstreamError('Provider "$id" failed during $operation.');
    String? response;
    try {
      for (var step = 0; step <= 512; step++) {
        final result = await worker.step(
          call,
          step == 0 ? start : null,
          response,
        );
        if (result == null) throw failure;
        final value = result['value'];
        if (value is! Map<String, Object?>) throw failure;
        if (result['done'] == true) return value;
        if (request == null) {
          throw const ForbiddenError('Provider capability unavailable.');
        }
        if (step == 512) break;
        response = jsonEncode(await request(value));
      }
      throw const UpstreamError('Provider request limit reached.');
    } finally {
      worker.finish(call);
    }
  }

  /// Evicts cached runtime state for [id] so updates or removals take effect
  /// immediately. In-flight calls finish on their existing runtime before it
  /// is disposed.
  void evict(String id) {
    final index = id.hashCode % _workers.length;
    _workers[index]?.evict(id);
  }

  /// Returns the cached engine IDs held by the worker serving [id].
  @visibleForTesting
  Future<Set<String>> debugEngineIdsFor(String id) async {
    final index = id.hashCode % _workers.length;
    final worker = _workers[index];
    if (worker == null) return const <String>{};
    return worker.debugEngineIds();
  }

  void close() {
    if (_closed) return;
    _closed = true;
    for (var index = 0; index < _workers.length; index++) {
      final worker = _workers[index];
      _workers[index] = null;
      worker?.close();
    }
  }
}

ProviderPool? _sharedProviderPool;

/// Returns the process-wide default [ProviderPool] shared by
/// `ProviderExtension`, `CatalogExtension`, and `MetadataExtensionHost` when no
/// custom pool is injected.
ProviderPool sharedProviderPool() => _sharedProviderPool ??= ProviderPool();

/// Closes and clears the default shared [ProviderPool], if one has been
/// created. Subsequent calls to [sharedProviderPool] lazily allocate a fresh
/// pool.
void closeSharedProviderPool() {
  final pool = _sharedProviderPool;
  _sharedProviderPool = null;
  pool?.close();
}

typedef _Start = (String, String, String);
typedef _Step = (int, _Start?, String?);
typedef _Result = Map<String, Object?>?;

final class _Worker {
  _Worker(Duration idle, int maxInactiveEngines, this.onClose) {
    port.handler = _receive;
    unawaited(_spawn(idle, maxInactiveEngines));
  }
  final void Function() onClose;
  final port = RawReceivePort();
  final pending = <int, Completer<_Result>>{};
  final backlog = <Object>[];
  SendPort? commands;
  bool closed = false;

  Future<void> _spawn(Duration idle, int maxInactiveEngines) async {
    try {
      final isolate = await Isolate.spawn(
        _run,
        (port.sendPort, idle, maxInactiveEngines),
        onExit: port.sendPort,
        onError: port.sendPort,
        debugName: 'provider-runner',
      );
      if (closed && commands == null) isolate.kill();
    } catch (_) {
      close();
    }
  }

  void _receive(Object? message) {
    if (message is SendPort) {
      commands = message;
      Isolate.current.addOnExitListener(message);
      for (final step in backlog) {
        message.send(step);
      }
      backlog.clear();
    } else if (message case (final int call, final _Result result)) {
      pending.remove(call)?.complete(result);
      port.keepIsolateAlive = pending.isNotEmpty;
    } else {
      close();
    }
  }

  Future<_Result> step(int call, _Start? start, String? response) {
    if (closed) return Future.value();
    final result = pending[call] = Completer<_Result>();
    port.keepIsolateAlive = true;
    final command = (call, start, response);
    if (commands case final SendPort target) {
      target.send(command);
    } else {
      backlog.add(command);
    }
    return result.future;
  }

  void finish(int call) => commands?.send(call);

  void evict(String id) {
    if (closed) return;
    if (commands case final SendPort target) {
      target.send(id);
    } else {
      backlog.add(id);
    }
  }

  Future<Set<String>> debugEngineIds() async {
    if (closed) return const <String>{};
    final replyPort = ReceivePort();
    try {
      final request = (replyPort.sendPort,);
      if (commands case final SendPort target) {
        target.send(request);
      } else {
        backlog.add(request);
      }
      final result = await replyPort.first;
      if (result is List<Object?>) {
        return result.cast<String>().toSet();
      }
      return const <String>{};
    } finally {
      replyPort.close();
    }
  }

  void close() {
    if (closed) return;
    closed = true;
    if (commands case final SendPort target) {
      Isolate.current.removeOnExitListener(target);
      target.send(null);
    }
    port.close();
    for (final result in pending.values) {
      result.complete(null);
    }
    pending.clear();
    onClose();
  }
}

final class _Engine {
  final runtime = JsRuntime()
    ..memoryLimit = 128 * 1024 * 1024
    ..maxStackSize = 256 * 1024;
  int active = 0;
  bool evicted = false;
  Timer? eviction;

  String evaluate(JsContext context, String source) {
    runtime.clearInterrupt();
    runtime.deadlineNanoseconds = QuickJs.nowNanoseconds() + 2000000000;
    final value = context.eval(source, filename: 'provider.js');
    try {
      return value.toDartString();
    } finally {
      value.dispose();
    }
  }

  void dispose() {
    eviction?.cancel();
    runtime.dispose();
  }
}

void _run((SendPort, Duration, int) init) {
  final (reply, idle, maxInactiveEngines) = init;
  final commands = ReceivePort();
  final engines = <String, _Engine>{};
  final evictedEngines = <_Engine>{};
  final inactive = <String>{};
  final calls = <int, (String, _Engine, JsContext)>{};

  void evictInactive(String id, [_Engine? expected]) {
    final engine = engines[id];
    if (engine == null) {
      inactive.remove(id);
      return;
    }
    if (expected != null && !identical(engine, expected)) return;
    if (inactive.remove(id)) {
      engines.remove(id);
      engine.dispose();
    }
  }

  void evictById(String id) {
    final engine = engines.remove(id);
    if (engine == null) return;
    inactive.remove(id);
    engine.eviction?.cancel();
    engine.eviction = null;
    engine.evicted = true;
    if (engine.active == 0) {
      engine.dispose();
    } else {
      evictedEngines.add(engine);
    }
  }

  void finish(int call) {
    final state = calls.remove(call);
    if (state == null) return;
    final (id, engine, context) = state;
    context.dispose();
    if (--engine.active == 0) {
      if (engine.evicted) {
        evictedEngines.remove(engine);
        engine.dispose();
      } else {
        inactive.remove(id);
        inactive.add(id);
        engine.eviction?.cancel();
        engine.eviction = Timer(idle, () => evictInactive(id, engine));
        while (inactive.length > maxInactiveEngines) {
          evictInactive(inactive.first);
        }
      }
    }
  }

  reply.send(commands.sendPort);
  commands.listen((Object? message) {
    if (message == null) {
      commands.close();
      for (final state in calls.values) {
        state.$3.dispose();
      }
      calls.clear();
      for (final engine in engines.values) {
        engine.dispose();
      }
      for (final engine in evictedEngines) {
        engine.dispose();
      }
      engines.clear();
      evictedEngines.clear();
      inactive.clear();
      return;
    }
    if (message is int) {
      finish(message);
      return;
    }
    if (message is String) {
      evictById(message);
      return;
    }
    if (message case (final SendPort inspector,)) {
      inspector.send(engines.keys.toList(growable: false));
      return;
    }
    final (call, start, response) = message as _Step;
    _Result result;
    try {
      if (start != null) {
        final (id, script, args) = start;
        final engine = engines.putIfAbsent(id, _Engine.new);
        engine.runtime.clearInterrupt();
        engine.runtime.deadlineNanoseconds = null;
        final context = engine.runtime.newContext();
        engine.eviction?.cancel();
        inactive.remove(id);
        engine.active++;
        calls[call] = (id, engine, context);
        engine.evaluate(
          context,
          '$script\n;const iterator=provider(...JSON.parse(${jsonEncode(args)}));void 0',
        );
      }
      final (_, engine, context) = calls[call]!;
      final raw = engine.evaluate(
        context,
        'JSON.stringify(iterator.next(JSON.parse(${jsonEncode(response ?? 'null')})))',
      );
      if (raw.length > 32 * 1024 * 1024) throw const FormatException();
      result = jsonDecode(raw) as Map<String, Object?>;
    } catch (_) {
      // Never forward JS errors, which may include private response data.
      result = null;
    }
    if (result == null || result['done'] == true) finish(call);
    reply.send((call, result));
  });
}
