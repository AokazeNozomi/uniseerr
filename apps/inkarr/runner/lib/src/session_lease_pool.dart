import 'dart:async';

import 'package:logging/logging.dart';
import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:unisource/unisource.dart';

final class _LeasedSession {
  _LeasedSession(
    this.session, {
    required this.stagedId,
    required this.logger,
    this.redactor,
  });

  final UnisourceSession session;
  final String stagedId;
  final Logger logger;
  final SecretRedactor? redactor;
  int activeUsers = 0;
  bool retired = false;
  bool _closed = false;

  void acquire() {
    if (retired) {
      throw StateError('Cannot acquire a retired session.');
    }
    activeUsers += 1;
  }

  Future<void> release() async {
    activeUsers -= 1;
    if (retired && activeUsers == 0) {
      await _closeOnce();
    }
  }

  Future<void> retire() async {
    retired = true;
    if (activeUsers == 0) {
      await _closeOnce();
    }
  }

  void retireDetached() {
    retired = true;
    if (activeUsers == 0) {
      unawaited(_closeOnce());
    }
  }

  Future<void> _closeOnce() async {
    if (_closed) {
      return;
    }
    _closed = true;
    try {
      await session.close();
    } on Object catch (error) {
      final rawMessage = error.toString();
      final message = redactor?.redactString(rawMessage) ?? rawMessage;
      logger.warning('Failed to close session for "$stagedId": $message');
    }
  }
}

final class _SessionSlot {
  int generation = 0;
  _LeasedSession? handle;
  String? settingsHash;
  Future<_LeasedSession>? opening;
  String? openingSettingsHash;
  int openingGeneration = -1;
}

/// Manages reference-counted [UnisourceSession] handles per staged artifact so
/// revocations, setting changes, and deletions detach immediately and defer
/// `session.close()` until all in-flight RPC operations finish.
final class SessionLeasePool {
  SessionLeasePool({Logger? logger, this._redactor})
    : _logger = logger ?? Logger('inkarr_runner.session_pool');

  final Logger _logger;
  final SecretRedactor? _redactor;
  final Map<String, _SessionSlot> _slots = <String, _SessionSlot>{};

  _SessionSlot _slotFor(String stagedId) =>
      _slots.putIfAbsent(stagedId, _SessionSlot.new);

  /// Installs a pre-opened [session] under [stagedId], deferring close of any
  /// superseded leased session until its active callers finish.
  void register(
    String stagedId,
    UnisourceSession session, {
    String? settingsHash,
  }) {
    final safeId = validateSafeIdentifier(stagedId, fieldName: 'stagedId');
    final slot = _slotFor(safeId);
    final previous = slot.handle;
    slot
      ..generation += 1
      ..opening = null
      ..openingSettingsHash = null
      ..openingGeneration = -1
      ..handle = _LeasedSession(
        session,
        stagedId: safeId,
        logger: _logger,
        redactor: _redactor,
      )
      ..settingsHash = settingsHash;
    previous?.retireDetached();
  }

  /// Acquires a lease for [stagedId] (opening via [openSession] if absent or
  /// settings changed), executes [action], and releases the lease cleanly.
  Future<T> withLease<T>(
    String stagedId, {
    required String settingsHash,
    required Future<UnisourceSession> Function() openSession,
    required Future<T> Function(UnisourceSession session) action,
  }) async {
    final handle = await _acquireHandle(
      stagedId,
      settingsHash: settingsHash,
      openSession: openSession,
    );
    try {
      return await action(handle.session);
    } finally {
      await handle.release();
    }
  }

  /// Resolves a [UnisourceSession] for [stagedId] without retaining a lease
  /// after completion.
  Future<UnisourceSession> resolve(
    String stagedId, {
    required String settingsHash,
    required Future<UnisourceSession> Function() openSession,
  }) async {
    final handle = await _acquireHandle(
      stagedId,
      settingsHash: settingsHash,
      openSession: openSession,
    );
    try {
      return handle.session;
    } finally {
      await handle.release();
    }
  }

  /// Detaches the active session for [stagedId] synchronously and defers
  /// closing it until any in-flight leased RPCs complete.
  void detachAndRetire(String stagedId) {
    final safeId = validateSafeIdentifier(stagedId, fieldName: 'stagedId');
    final slot = _slots[safeId];
    if (slot == null) {
      return;
    }
    final previous = slot.handle;
    slot
      ..generation += 1
      ..opening = null
      ..openingSettingsHash = null
      ..openingGeneration = -1
      ..handle = null
      ..settingsHash = null;
    previous?.retireDetached();
  }

  /// Removes [stagedId]'s slot and awaits closing its session when idle, or
  /// defers closing until active leased RPCs finish.
  Future<void> closeSlot(String stagedId) async {
    final safeId = validateSafeIdentifier(stagedId, fieldName: 'stagedId');
    final slot = _slots.remove(safeId);
    if (slot == null) {
      return;
    }
    final previous = slot.handle;
    slot
      ..generation += 1
      ..opening = null
      ..openingSettingsHash = null
      ..openingGeneration = -1
      ..handle = null
      ..settingsHash = null;
    if (previous != null) {
      await previous.retire();
    }
  }

  /// Detaches and retires all slots, isolating individual `close()` failures.
  Future<void> closeAll() async {
    final slots = _slots.values.toList(growable: false);
    _slots.clear();
    final handles = <_LeasedSession>[];
    for (final slot in slots) {
      final handle = slot.handle;
      slot
        ..generation += 1
        ..opening = null
        ..openingSettingsHash = null
        ..openingGeneration = -1
        ..handle = null
        ..settingsHash = null;
      if (handle != null) {
        handles.add(handle);
      }
    }
    for (final handle in handles) {
      await handle.retire();
    }
  }

  Future<_LeasedSession> _acquireHandle(
    String stagedId, {
    required String settingsHash,
    required Future<UnisourceSession> Function() openSession,
  }) async {
    final safeId = validateSafeIdentifier(stagedId, fieldName: 'stagedId');
    final slot = _slotFor(safeId);

    final existing = slot.handle;
    if (existing != null &&
        !existing.retired &&
        (slot.settingsHash == null || slot.settingsHash == settingsHash)) {
      existing.acquire();
      return existing;
    }

    final inFlight = slot.opening;
    if (inFlight != null &&
        slot.openingSettingsHash == settingsHash &&
        slot.openingGeneration == slot.generation) {
      final generation = slot.openingGeneration;
      final handle = await inFlight;
      if (handle.retired ||
          slot.generation != generation ||
          !identical(_slots[safeId], slot)) {
        throw ConflictError(
          'Session for staged artifact "$safeId" was invalidated while opening.',
        );
      }
      handle.acquire();
      return handle;
    }

    final generation = ++slot.generation;
    final previousHandle = slot.handle;
    slot
      ..handle = null
      ..settingsHash = null;

    final future = _openAndInstallHandle(
      safeId: safeId,
      slot: slot,
      previousHandle: previousHandle,
      settingsHash: settingsHash,
      generation: generation,
      openSession: openSession,
    );
    slot
      ..opening = future
      ..openingSettingsHash = settingsHash
      ..openingGeneration = generation;
    try {
      final handle = await future;
      if (handle.retired ||
          slot.generation != generation ||
          !identical(_slots[safeId], slot)) {
        throw ConflictError(
          'Session for staged artifact "$safeId" was invalidated while opening.',
        );
      }
      handle.acquire();
      return handle;
    } finally {
      if (identical(slot.opening, future)) {
        slot
          ..opening = null
          ..openingSettingsHash = null
          ..openingGeneration = -1;
      }
    }
  }

  Future<_LeasedSession> _openAndInstallHandle({
    required String safeId,
    required _SessionSlot slot,
    required _LeasedSession? previousHandle,
    required String settingsHash,
    required int generation,
    required Future<UnisourceSession> Function() openSession,
  }) async {
    if (previousHandle != null) {
      await previousHandle.retire();
    }
    if (slot.generation != generation || !identical(_slots[safeId], slot)) {
      throw ConflictError(
        'Session for staged artifact "$safeId" was invalidated while opening.',
      );
    }
    final session = await openSession();
    if (slot.generation != generation || !identical(_slots[safeId], slot)) {
      try {
        await session.close();
      } on Object catch (error) {
        final rawMessage = error.toString();
        final message = _redactor?.redactString(rawMessage) ?? rawMessage;
        _logger.warning('Failed to close session for "$safeId": $message');
      }
      throw ConflictError(
        'Session for staged artifact "$safeId" was invalidated while opening.',
      );
    }
    final handle = _LeasedSession(
      session,
      stagedId: safeId,
      logger: _logger,
      redactor: _redactor,
    );
    slot
      ..handle = handle
      ..settingsHash = settingsHash;
    return handle;
  }
}
