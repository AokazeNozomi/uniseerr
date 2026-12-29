import 'package:sqlite3/sqlite3.dart';

import '../../storage/sqlite_helpers.dart';
import 'arr_records.dart';

/// Persistent SQLite repository for `fulfillment_requests`.
final class FulfillmentRequestRepository {
  const FulfillmentRequestRepository(this._manager);

  final SqliteDatabaseManager _manager;

  void insert(FulfillmentRequestRecord record) {
    _manager.database.execute(
      'INSERT INTO fulfillment_requests ('
      '  remote_request_id, uniseerr_request_id, provider_id, external_id, '
      '  title, requested_by, requested_by_user_id, status, progress_percent, '
      '  stage, message, error, library_external_id, download_client, '
      '  download_id, is_adult, created_at, updated_at'
      ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);',
      <Object?>[
        record.remoteRequestId,
        record.uniseerrRequestId,
        record.providerId,
        record.externalId,
        record.title,
        record.requestedBy,
        record.requestedByUserId,
        record.status,
        record.progressPercent,
        record.stage,
        record.message,
        record.error,
        record.libraryExternalId,
        record.downloadClient,
        record.downloadId,
        record.isAdult ? 1 : 0,
        record.createdAt,
        record.updatedAt,
      ],
    );
  }

  FulfillmentRequestRecord? findById(String remoteRequestId) {
    final rows = _manager.database.select(
      'SELECT * FROM fulfillment_requests WHERE remote_request_id = ? LIMIT 1;',
      <Object?>[remoteRequestId],
    );
    if (rows.isEmpty) {
      return null;
    }
    return mapRow(rows.first);
  }

  List<FulfillmentRequestRecord> listByIds(List<String> ids) {
    if (ids.isEmpty) {
      return const <FulfillmentRequestRecord>[];
    }
    final placeholders = List<String>.filled(ids.length, '?').join(', ');
    final rows = _manager.database.select(
      'SELECT * FROM fulfillment_requests '
      'WHERE remote_request_id IN ($placeholders) '
      'ORDER BY updated_at DESC;',
      ids,
    );
    return rows.map(mapRow).toList(growable: false);
  }

  List<FulfillmentRequestRecord> listRecent({int limit = 50}) {
    final rows = _manager.database.select(
      'SELECT * FROM fulfillment_requests ORDER BY updated_at DESC LIMIT ?;',
      <Object?>[limit],
    );
    return rows.map(mapRow).toList(growable: false);
  }

  FulfillmentRequestRecord? updateProgress({
    required String remoteRequestId,
    required String status,
    required double progressPercent,
    required String stage,
    String? message,
    String? error,
    String? libraryExternalId,
    String? downloadClient,
    String? downloadId,
    bool? isAdult,
  }) {
    final now = formatSqliteUtcTimestamp(DateTime.now());
    _manager.database.execute(
      'UPDATE fulfillment_requests SET '
      '  status = ?, progress_percent = ?, stage = ?, '
      '  message = ?, error = ?, '
      '  library_external_id = COALESCE(?, library_external_id), '
      '  download_client = COALESCE(?, download_client), '
      '  download_id = COALESCE(?, download_id), '
      '  is_adult = CASE WHEN is_adult = 1 OR ? = 1 THEN 1 ELSE 0 END, '
      '  updated_at = ? '
      'WHERE remote_request_id = ?;',
      <Object?>[
        status,
        progressPercent,
        stage,
        message,
        error,
        libraryExternalId,
        downloadClient,
        downloadId,
        isAdult == true ? 1 : 0,
        now,
        remoteRequestId,
      ],
    );
    return findById(remoteRequestId);
  }

  /// Maps a SQLite `fulfillment_requests` row into a [FulfillmentRequestRecord].
  static FulfillmentRequestRecord mapRow(Row row) => FulfillmentRequestRecord(
    remoteRequestId: row['remote_request_id'] as String,
    uniseerrRequestId: row['uniseerr_request_id'] as int?,
    providerId: row['provider_id'] as String,
    externalId: row['external_id'] as String,
    title: row['title'] as String,
    requestedBy: row['requested_by'] as String,
    requestedByUserId: row['requested_by_user_id'] as int?,
    status: row['status'] as String,
    progressPercent: (row['progress_percent'] as num).toDouble(),
    stage: row['stage'] as String,
    message: row['message'] as String?,
    error: row['error'] as String?,
    libraryExternalId: row['library_external_id'] as String?,
    downloadClient: row['download_client'] as String?,
    downloadId: row['download_id'] as String?,
    isAdult: (row['is_adult'] as int) != 0,
    createdAt: row['created_at'] as String,
    updatedAt: row['updated_at'] as String,
  );
}
