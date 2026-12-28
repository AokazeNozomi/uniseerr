import 'dart:async';

import 'package:logging/logging.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'library_sync_service.dart';
import 'request_service.dart';
import 'watch_rule_service.dart';

/// Coordinates periodic background library sync, fallback request status
/// polling, and scheduled watch-rule evaluation with overlap guards and clean
/// shutdown awaiting.
class PortalScheduler {
  PortalScheduler({
    required this.librarySyncService,
    required this.requestService,
    required this.watchRuleService,
    this.librarySyncInterval = const Duration(minutes: 15),
    this.requestPollInterval = const Duration(seconds: 60),
    this.watchRuleInterval = const Duration(minutes: 60),
    SecretRedactor? redactor,
    Logger? logger,
  }) : redactor = redactor ?? SecretRedactor(),
       _logger = logger ?? Logger('uniseerr.scheduler');

  final LibrarySyncService librarySyncService;
  final RequestService requestService;
  final WatchRuleService watchRuleService;
  final Duration librarySyncInterval;
  final Duration requestPollInterval;
  final Duration watchRuleInterval;
  final SecretRedactor redactor;
  final Logger _logger;

  Timer? _syncTimer;
  Timer? _pollTimer;
  Timer? _watchTimer;
  Future<void>? _syncFuture;
  Future<void>? _pollFuture;
  Future<void>? _watchFuture;
  bool _started = false;
  bool _stopped = false;

  /// Starts periodic timers for every configured interval > [Duration.zero].
  void start() {
    if (_started || _stopped) {
      return;
    }
    _started = true;
    if (librarySyncInterval > Duration.zero) {
      _syncTimer = Timer.periodic(
        librarySyncInterval,
        (_) => unawaited(runLibrarySyncTick()),
      );
    }
    if (requestPollInterval > Duration.zero) {
      _pollTimer = Timer.periodic(
        requestPollInterval,
        (_) => unawaited(runRequestPollTick()),
      );
    }
    if (watchRuleInterval > Duration.zero) {
      _watchTimer = Timer.periodic(
        watchRuleInterval,
        (_) => unawaited(runWatchRulesTick()),
      );
    }
  }

  /// Runs one library sync tick if none is currently in flight.
  Future<void> runLibrarySyncTick() async {
    if (_stopped || _syncFuture != null) {
      return;
    }
    final future = () async {
      try {
        await librarySyncService.syncAll();
      } on Object catch (error) {
        _logger.warning(
          'Scheduled library sync failed: '
          '${redactor.redactString(error.toString())}',
        );
      }
    }();
    _syncFuture = future;
    try {
      await future;
    } finally {
      if (identical(_syncFuture, future)) {
        _syncFuture = null;
      }
    }
  }

  /// Runs one request polling/reconciliation tick if none is currently in flight.
  Future<void> runRequestPollTick() async {
    if (_stopped || _pollFuture != null) {
      return;
    }
    final future = () async {
      try {
        await requestService.pollActiveRequests();
      } on Object catch (error) {
        _logger.warning(
          'Scheduled request poll failed: '
          '${redactor.redactString(error.toString())}',
        );
      }
    }();
    _pollFuture = future;
    try {
      await future;
    } finally {
      if (identical(_pollFuture, future)) {
        _pollFuture = null;
      }
    }
  }

  /// Runs one watch-rule evaluation tick if none is currently in flight.
  Future<void> runWatchRulesTick() async {
    if (_stopped || _watchFuture != null) {
      return;
    }
    final future = () async {
      try {
        await watchRuleService.runScheduledRules();
      } on Object catch (error) {
        _logger.warning(
          'Scheduled watch-rule evaluation failed: '
          '${redactor.redactString(error.toString())}',
        );
      }
    }();
    _watchFuture = future;
    try {
      await future;
    } finally {
      if (identical(_watchFuture, future)) {
        _watchFuture = null;
      }
    }
  }

  /// Cancels all timers and waits for any currently executing ticks to finish.
  Future<void> stop() async {
    _stopped = true;
    _syncTimer?.cancel();
    _pollTimer?.cancel();
    _watchTimer?.cancel();
    _syncTimer = null;
    _pollTimer = null;
    _watchTimer = null;
    final active = <Future<void>>[?_syncFuture, ?_pollFuture, ?_watchFuture];
    if (active.isNotEmpty) {
      await Future.wait(active);
    }
  }
}
