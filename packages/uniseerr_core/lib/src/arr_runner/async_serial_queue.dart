import 'dart:async';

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

/// Alias describing [AsyncSerialQueue] when serializing staged artifact
/// mutations.
typedef ArtifactStageLock = AsyncSerialQueue;
