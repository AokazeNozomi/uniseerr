import 'dart:async';

import 'package:meta/meta.dart';

/// Serializes asynchronous actions in strict FIFO order so filesystem staging
/// or single-writer operations never interleave.
final class AsyncSerialQueue {
  Future<void> _tail = Future<void>.value();

  /// Executes [action] after all previously queued actions have completed,
  /// forwarding its result or error without stalling subsequent work.
  Future<T> run<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    final previous = _tail;
    final current = Completer<void>();
    _tail = current.future;

    () async {
      await previous;
      try {
        completer.complete(await action());
      } on Object catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      } finally {
        current.complete();
      }
    }();

    return completer.future;
  }
}

/// Serializes asynchronous actions per [key] while allowing independent keys to
/// run concurrently. Idle key entries are pruned when their tail completes.
final class KeyedAsyncSerialQueue {
  final Map<String, Future<void>> _tails = <String, Future<void>>{};

  /// Number of keys with active or queued work (exposed for testing idle cleanup).
  @visibleForTesting
  int get activeKeyCount => _tails.length;

  /// Executes [action] after all previously queued actions for [key] finish.
  Future<T> run<T>(String key, Future<T> Function() action) {
    final completer = Completer<T>();
    final previous = _tails[key] ?? Future<void>.value();
    final current = Completer<void>();
    _tails[key] = current.future;

    () async {
      await previous;
      try {
        completer.complete(await action());
      } on Object catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      } finally {
        if (identical(_tails[key], current.future)) {
          final _ = _tails.remove(key);
        }
        current.complete();
      }
    }();

    return completer.future;
  }
}
