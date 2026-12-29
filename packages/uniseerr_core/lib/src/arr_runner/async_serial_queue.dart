import '../security/async_serial_queue.dart';

export '../security/async_serial_queue.dart' show AsyncSerialQueue;

/// Alias describing [AsyncSerialQueue] when serializing staged artifact
/// mutations.
typedef ArtifactStageLock = AsyncSerialQueue;
