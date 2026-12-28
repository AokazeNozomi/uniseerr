import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:quickjs/quickjs.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Hashing an ID keeps every QuickJS handle on the isolate that created it.
/// Only synchronous generator steps enter the queue. HTTP stays on the caller.
final class ProviderPool {
  ProviderPool({int workers = 4, this.idle = const Duration(minutes: 5)})
    : _workers = List.filled(
        RangeError.checkValueInInterval(workers, 1, 64),
        null,
      );
  final Duration idle;
  final List<_Worker?> _workers;
  int _sequence = 0;

  Future<Map<String, Object?>> invoke(
    String id,
    String source,
    String operation,
    Map<String, Object?> input, {
    Future<Map<String, Object?>> Function(Map<String, Object?>)? request,
  }) async {
    final start = (id, source, jsonEncode([operation, input]));
    final index = id.hashCode % _workers.length;
    final worker = _workers[index] ??= _Worker(idle, () {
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

  void close() {
    for (final worker in _workers) {
      worker?.close();
    }
  }
}

typedef _Start = (String, String, String);
typedef _Step = (int, _Start?, String?);
typedef _Result = Map<String, Object?>?;

final class _Worker {
  _Worker(Duration idle, this.onClose) {
    port.handler = _receive;
    unawaited(_spawn(idle));
  }
  final void Function() onClose;
  final port = RawReceivePort();
  final pending = <int, Completer<_Result>>{};
  final backlog = <_Step>[];
  SendPort? commands;
  bool closed = false;

  Future<void> _spawn(Duration idle) async {
    try {
      final isolate = await Isolate.spawn(
        _run,
        (port.sendPort, idle),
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

void _run((SendPort, Duration) init) {
  final (reply, idle) = init;
  final commands = ReceivePort();
  final engines = <String, _Engine>{};
  final inactive = <String>{};
  final calls = <int, (String, JsContext)>{};
  void evict(String id) {
    if (inactive.remove(id)) engines.remove(id)!.dispose();
  }

  void finish(int call) {
    final state = calls.remove(call);
    if (state == null) return;
    final (id, context) = state;
    context.dispose();
    final engine = engines[id]!;
    if (--engine.active == 0) {
      inactive.add(id);
      engine.eviction = Timer(idle, () => evict(id));
      if (inactive.length > 4) evict(inactive.first);
    }
  }

  reply.send(commands.sendPort);
  commands.listen((Object? message) {
    if (message == null) {
      commands.close();
      for (final state in calls.values) {
        state.$2.dispose();
      }
      calls.clear();
      for (final engine in engines.values) {
        engine.dispose();
      }
      engines.clear();
      inactive.clear();
      return;
    }
    if (message is int) {
      finish(message);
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
        calls[call] = (id, context);
        engine.evaluate(
          context,
          '$script\n;const iterator=provider(...JSON.parse(${jsonEncode(args)}));void 0',
        );
      }
      final (id, context) = calls[call]!;
      final raw = engines[id]!.evaluate(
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
