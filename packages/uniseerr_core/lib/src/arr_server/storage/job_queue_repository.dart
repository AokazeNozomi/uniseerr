import 'dart:convert';

import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../fulfillment/json_readers.dart';
import '../../storage/sqlite_helpers.dart';
import 'arr_records.dart';
import 'fulfillment_request_repository.dart';

final Logger _logger = Logger('arr.job_queue');

/// Persistent SQLite repository for `job_queue`.
final class JobQueueRepository {
  const JobQueueRepository(this._manager, {this.clock});

  final SqliteDatabaseManager _manager;
  final DateTime Function()? clock;

  DateTime _now() => (clock ?? DateTime.now)();

  JobRecord enqueue({
    required String jobType,
    required Map<String, Object?> payload,
    int maxAttempts = 3,
    DateTime? nextRunAt,
    DateTime? now,
  }) {
    return _manager.runInImmediateTransaction(
      (database) => enqueueInTransaction(
        database,
        jobType: jobType,
        payload: payload,
        maxAttempts: maxAttempts,
        nextRunAt: nextRunAt,
        now: now,
      ),
    );
  }

  /// Inserts a pending job inside an active [database] transaction.
  JobRecord enqueueInTransaction(
    Database database, {
    required String jobType,
    required Map<String, Object?> payload,
    int maxAttempts = 3,
    DateTime? nextRunAt,
    DateTime? now,
  }) {
    final nowUtc = (now ?? _now()).toUtc();
    final createdAt = formatSqliteUtcTimestamp(nowUtc);
    final scheduled = formatSqliteUtcTimestamp(nextRunAt ?? nowUtc);
    database.execute(
      'INSERT INTO job_queue ('
      '  job_type, payload_json, status, attempts, max_attempts, '
      '  next_run_at, last_error, created_at, updated_at'
      ') VALUES (?, ?, ?, 0, ?, ?, NULL, ?, ?);',
      <Object?>[
        jobType,
        jsonEncode(payload),
        'pending',
        maxAttempts,
        scheduled,
        createdAt,
        createdAt,
      ],
    );
    final id = database.lastInsertRowId;
    final rows = database.select(
      'SELECT * FROM job_queue WHERE id = ? LIMIT 1;',
      <Object?>[id],
    );
    return _mapJob(rows.first);
  }

  /// Atomically claims the next due pending job and increments its attempt count.
  JobRecord? claimNextDue({DateTime? now}) {
    final reference = formatSqliteUtcTimestamp(now ?? _now());
    const normalizedNextRunAt =
        'CASE '
        "WHEN length(next_run_at) = 24 AND substr(next_run_at, 24, 1) = 'Z' "
        "  THEN substr(next_run_at, 1, 23) || '000Z' "
        "WHEN length(next_run_at) = 20 AND substr(next_run_at, 20, 1) = 'Z' "
        "  THEN substr(next_run_at, 1, 19) || '.000000Z' "
        'ELSE next_run_at '
        'END';
    return _manager.runInImmediateTransaction((database) {
      final rows = database.select(
        'SELECT * FROM job_queue '
        "WHERE status = 'pending' AND $normalizedNextRunAt <= ? "
        'ORDER BY $normalizedNextRunAt ASC, id ASC LIMIT 1;',
        <Object?>[reference],
      );
      if (rows.isEmpty) {
        return null;
      }
      final row = rows.first;
      final id = row['id'] as int;
      final nextAttempts = (row['attempts'] as int) + 1;
      database.execute(
        "UPDATE job_queue SET status = 'running', attempts = ?, updated_at = ? "
        'WHERE id = ?;',
        <Object?>[nextAttempts, reference, id],
      );
      final updated = database.select(
        'SELECT * FROM job_queue WHERE id = ? LIMIT 1;',
        <Object?>[id],
      );
      return _mapJob(updated.first);
    });
  }

  void markCompleted(int id) {
    _manager.database.execute(
      "UPDATE job_queue SET status = 'completed', last_error = NULL, updated_at = ? "
      "WHERE id = ? AND status != 'cancelled';",
      <Object?>[formatSqliteUtcTimestamp(_now()), id],
    );
  }

  void reschedule({
    required int id,
    required DateTime nextRunAt,
    String? error,
  }) {
    _manager.database.execute(
      "UPDATE job_queue SET status = 'pending', next_run_at = ?, "
      "last_error = ?, updated_at = ? WHERE id = ? AND status != 'cancelled';",
      <Object?>[
        formatSqliteUtcTimestamp(nextRunAt),
        error,
        formatSqliteUtcTimestamp(_now()),
        id,
      ],
    );
  }

  /// Reschedules an existing job row in place with an updated [payload],
  /// resetting attempts and clearing any prior error.
  void rescheduleWithPayload(
    int id, {
    required Map<String, Object?> payload,
    required DateTime nextRunAt,
  }) {
    _manager.database.execute(
      "UPDATE job_queue SET status = 'pending', payload_json = ?, "
      'next_run_at = ?, attempts = 0, last_error = NULL, updated_at = ? '
      "WHERE id = ? AND status != 'cancelled';",
      <Object?>[
        jsonEncode(payload),
        formatSqliteUtcTimestamp(nextRunAt),
        formatSqliteUtcTimestamp(_now()),
        id,
      ],
    );
  }

  void markFailed(int id, String error) {
    _manager.database.execute(
      "UPDATE job_queue SET status = 'failed', last_error = ?, updated_at = ? "
      "WHERE id = ? AND status != 'cancelled';",
      <Object?>[error, formatSqliteUtcTimestamp(_now()), id],
    );
  }

  void markCancelled(int id) {
    _manager.database.execute(
      "UPDATE job_queue SET status = 'cancelled', updated_at = ? WHERE id = ?;",
      <Object?>[formatSqliteUtcTimestamp(_now()), id],
    );
  }

  /// Recovers jobs left in `'running'` state after an unclean server restart.
  @visibleForTesting
  int recoverInterruptedJobs({DateTime? now}) {
    return recoverInterruptedJobsWithFailedRequests(now: now).recoveredCount;
  }

  /// Recovers interrupted jobs and returns any linked `fulfillment_requests`
  /// transitioned to `'failed'` so the worker can emit signed webhooks.
  ({int recoveredCount, List<FulfillmentRequestRecord> failedRequests})
  recoverInterruptedJobsWithFailedRequests({DateTime? now}) {
    final reference = formatSqliteUtcTimestamp(now ?? _now());
    return _manager.runInImmediateTransaction((database) {
      database.execute(
        "UPDATE job_queue SET status = 'pending', next_run_at = ?, updated_at = ? "
        "WHERE status = 'running' AND attempts < max_attempts;",
        <Object?>[reference, reference],
      );
      final requeued = database.updatedRows;
      final exhaustedRows = database.select(
        'SELECT payload_json FROM job_queue '
        "WHERE status = 'running' AND attempts >= max_attempts;",
      );
      final exhaustedRequestIds = <String>{};
      for (final row in exhaustedRows) {
        final payload = _decodeObjectMap(row['payload_json'] as String);
        final remoteRequestId = payload['remoteRequestId'];
        if (remoteRequestId is String && remoteRequestId.isNotEmpty) {
          exhaustedRequestIds.add(remoteRequestId);
        }
      }
      database.execute(
        "UPDATE job_queue SET status = 'failed', "
        "last_error = 'Job interrupted by server restart.', updated_at = ? "
        "WHERE status = 'running' AND attempts >= max_attempts;",
        <Object?>[reference],
      );
      final failed = database.updatedRows;
      final failedRequests = <FulfillmentRequestRecord>[];
      for (final remoteRequestId in exhaustedRequestIds) {
        database.execute(
          "UPDATE fulfillment_requests SET status = 'failed', stage = 'failed', "
          "error = 'Job interrupted by server restart.', updated_at = ? "
          'WHERE remote_request_id = ? '
          "AND status NOT IN ('completed', 'failed', 'cancelled');",
          <Object?>[reference, remoteRequestId],
        );
        if (database.updatedRows > 0) {
          final updatedRows = database.select(
            'SELECT * FROM fulfillment_requests WHERE remote_request_id = ? LIMIT 1;',
            <Object?>[remoteRequestId],
          );
          if (updatedRows.isNotEmpty) {
            failedRequests.add(
              FulfillmentRequestRepository.mapRow(updatedRows.first),
            );
          }
        }
      }
      return (
        recoveredCount: requeued + failed,
        failedRequests: failedRequests,
      );
    });
  }

  @visibleForTesting
  void cancelForRequest(String remoteRequestId) {
    _manager.runInImmediateTransaction(
      (database) => cancelForRequestInTransaction(database, remoteRequestId),
    );
  }

  /// Cancels pending or running jobs for [remoteRequestId] inside an active
  /// [database] transaction.
  void cancelForRequestInTransaction(
    Database database,
    String remoteRequestId,
  ) {
    final now = formatSqliteUtcTimestamp(_now());
    final rows = database.select(
      "SELECT id, payload_json FROM job_queue WHERE status IN ('pending', 'running');",
    );
    for (final row in rows) {
      final payload = _decodeObjectMap(row['payload_json'] as String);
      if (payload['remoteRequestId'] == remoteRequestId) {
        database.execute(
          "UPDATE job_queue SET status = 'cancelled', updated_at = ? WHERE id = ?;",
          <Object?>[now, row['id'] as int],
        );
      }
    }
  }

  List<JobRecord> listRecent({int limit = 100}) {
    final rows = _manager.database.select(
      'SELECT * FROM job_queue ORDER BY id DESC LIMIT ?;',
      <Object?>[limit],
    );
    return rows.map(_mapJob).toList(growable: false);
  }

  static JobRecord _mapJob(Row row) => JobRecord(
    id: row['id'] as int,
    jobType: row['job_type'] as String,
    payload: _decodeObjectMap(row['payload_json'] as String),
    status: row['status'] as String,
    attempts: row['attempts'] as int,
    maxAttempts: row['max_attempts'] as int,
    nextRunAt: DateTime.parse(row['next_run_at'] as String).toUtc(),
    lastError: row['last_error'] as String?,
    createdAt: row['created_at'] as String,
    updatedAt: row['updated_at'] as String,
  );

  static Map<String, Object?> _decodeObjectMap(String raw) {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException catch (error) {
      _logger.warning('Ignoring malformed job payload_json: ${error.message}');
      return const <String, Object?>{};
    }
    if (decoded is! Map) {
      _logger.warning('Ignoring non-object job payload_json.');
      return const <String, Object?>{};
    }
    return stringKeyMap(decoded);
  }
}
