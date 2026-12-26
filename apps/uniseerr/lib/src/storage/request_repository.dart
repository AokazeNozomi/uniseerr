import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/media_identity.dart';
import 'uniseerr_models.dart';

/// SQLite repository for media requests and rolling quota usage events.
final class RequestRepository {
  RequestRepository(this._manager);

  final SqliteDatabaseManager _manager;

  Database get _database => _manager.database;

  /// Atomically enforces [quotaLimit] (when [enforceQuota] is `true`),
  /// inserts a new media request, and records its quota usage event inside one
  /// `IMMEDIATE` transaction.
  MediaRequestRecord createMediaRequestWithQuota({
    required CanonicalMediaId mediaId,
    required String title,
    required bool isAdult,
    required int requestedByUserId,
    required bool enforceQuota,
    required int quotaLimit,
    required DateTime quotaWindowStartUtc,
    RequestStatus status = RequestStatus.pending,
    String? fulfillmentInstanceId,
    String? remoteRequestId,
    double progressPercent = 0,
    String stage = 'queued',
    String? message,
    String? error,
    Map<String, Object?>? releaseOverride,
    Map<String, Object?> options = const <String, Object?>{},
    DateTime? now,
  }) {
    final createdAt = (now ?? DateTime.now()).toUtc();
    final timestamp = formatSqliteUtcTimestamp(createdAt);
    return _manager.runInImmediateTransaction((database) {
      if (enforceQuota) {
        final countRows = database.select(
          '''
          SELECT COUNT(*) AS count FROM quota_usage_events
          WHERE user_id = ? AND created_at >= ?;
          ''',
          <Object?>[
            requestedByUserId,
            formatSqliteUtcTimestamp(quotaWindowStartUtc),
          ],
        );
        final used = countRows.first['count'] as int;
        if (used >= quotaLimit) {
          throw const RateLimitError(
            'Request quota exceeded for the current rolling window.',
            code: 'quota_exceeded',
          );
        }
      }
      database.execute(
        '''
        INSERT INTO media_requests (
          media_type, provider_id, external_id, title, is_adult,
          requested_by_user_id, status, fulfillment_instance_id,
          remote_request_id, progress_percent, stage, message, error,
          release_override_json, options_json, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        ''',
        <Object?>[
          mediaId.mediaType.wireValue,
          mediaId.providerId,
          mediaId.externalId,
          _requireText(title, 'title'),
          isAdult ? 1 : 0,
          requestedByUserId,
          status.wireValue,
          _normalizeOptional(fulfillmentInstanceId),
          _normalizeOptional(remoteRequestId),
          progressPercent,
          stage,
          _normalizeOptional(message),
          _normalizeOptional(error),
          releaseOverride != null ? jsonEncode(releaseOverride) : null,
          jsonEncode(options),
          timestamp,
          timestamp,
        ],
      );
      final requestId = database.lastInsertRowId;
      database.execute(
        '''
        INSERT INTO quota_usage_events (user_id, media_type, request_id, created_at)
        VALUES (?, ?, ?, ?);
        ''',
        <Object?>[
          requestedByUserId,
          mediaId.mediaType.wireValue,
          requestId,
          timestamp,
        ],
      );
      return _selectById(database, requestId)!;
    });
  }

  /// Atomically transitions a `pending` request to `approved`, throwing
  /// [ConflictError] if another caller already moved it out of `pending`.
  MediaRequestRecord approvePendingMediaRequest(
    int requestId, {
    DateTime? now,
  }) {
    final timestamp = _isoNow(now);
    return _manager.runInImmediateTransaction((database) {
      final existing = _selectById(database, requestId);
      if (existing == null) {
        throw NotFoundError('Media request $requestId was not found.');
      }
      if (existing.status != RequestStatus.pending) {
        throw ConflictError(
          'Only pending requests can be approved (current status: ${existing.status.wireValue}).',
        );
      }
      database.execute(
        '''
        UPDATE media_requests
        SET status = ?, stage = ?, updated_at = ?
        WHERE id = ?;
        ''',
        <Object?>[
          RequestStatus.approved.wireValue,
          'approved',
          timestamp,
          requestId,
        ],
      );
      return _selectById(database, requestId)!;
    });
  }

  MediaRequestRecord createMediaRequest({
    required CanonicalMediaId mediaId,
    required String title,
    required bool isAdult,
    int? requestedByUserId,
    RequestStatus status = RequestStatus.pending,
    String? fulfillmentInstanceId,
    String? remoteRequestId,
    double progressPercent = 0,
    String stage = 'queued',
    String? message,
    String? error,
    Map<String, Object?>? releaseOverride,
    Map<String, Object?> options = const <String, Object?>{},
    DateTime? now,
  }) {
    final timestamp = _isoNow(now);
    _database.execute(
      '''
      INSERT INTO media_requests (
        media_type, provider_id, external_id, title, is_adult,
        requested_by_user_id, status, fulfillment_instance_id,
        remote_request_id, progress_percent, stage, message, error,
        release_override_json, options_json, created_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
      ''',
      <Object?>[
        mediaId.mediaType.wireValue,
        mediaId.providerId,
        mediaId.externalId,
        _requireText(title, 'title'),
        isAdult ? 1 : 0,
        requestedByUserId,
        status.wireValue,
        _normalizeOptional(fulfillmentInstanceId),
        _normalizeOptional(remoteRequestId),
        progressPercent,
        stage,
        _normalizeOptional(message),
        _normalizeOptional(error),
        releaseOverride != null ? jsonEncode(releaseOverride) : null,
        jsonEncode(options),
        timestamp,
        timestamp,
      ],
    );
    return getMediaRequestById(_database.lastInsertRowId)!;
  }

  MediaRequestRecord? getMediaRequestById(int requestId) =>
      _selectById(_database, requestId);

  MediaRequestRecord? getMediaRequestByRemote({
    required String fulfillmentInstanceId,
    required String remoteRequestId,
  }) {
    final rows = _database.select(
      '''
      SELECT * FROM media_requests
      WHERE fulfillment_instance_id = ? AND remote_request_id = ?
      LIMIT 1;
      ''',
      <Object?>[fulfillmentInstanceId, remoteRequestId],
    );
    return rows.isEmpty ? null : MediaRequestRecord.fromRow(rows.first);
  }

  /// Returns the latest non-cancelled, non-denied request for [mediaId],
  /// enforcing `is_adult = 0` when [allowAdult] is `false`.
  MediaRequestRecord? findActiveRequestForMedia(
    CanonicalMediaId mediaId, {
    required bool allowAdult,
  }) {
    final adultClause = allowAdult ? '' : ' AND is_adult = 0';
    final rows = _database.select(
      '''
      SELECT * FROM media_requests
      WHERE media_type = ? AND provider_id = ? AND external_id = ?
        AND status NOT IN (?, ?)$adultClause
      ORDER BY id DESC
      LIMIT 1;
      ''',
      <Object?>[
        mediaId.mediaType.wireValue,
        mediaId.providerId,
        mediaId.externalId,
        RequestStatus.cancelled.wireValue,
        RequestStatus.denied.wireValue,
      ],
    );
    return rows.isEmpty ? null : MediaRequestRecord.fromRow(rows.first);
  }

  /// Returns `true` if any stored request for [mediaId] is marked adult.
  bool hasAdultRequestForMedia(CanonicalMediaId mediaId) {
    final rows = _database.select(
      '''
      SELECT 1 FROM media_requests
      WHERE media_type = ? AND provider_id = ? AND external_id = ?
        AND is_adult = 1
      LIMIT 1;
      ''',
      <Object?>[
        mediaId.mediaType.wireValue,
        mediaId.providerId,
        mediaId.externalId,
      ],
    );
    return rows.isNotEmpty;
  }

  /// Permanently marks a media request as adult (`is_adult = 1`).
  void ratchetRequestAdult(int requestId, {DateTime? now}) {
    _database.execute(
      '''
      UPDATE media_requests
      SET is_adult = 1, updated_at = ?
      WHERE id = ?;
      ''',
      <Object?>[_isoNow(now), requestId],
    );
  }

  /// Permanently marks all library items and media requests associated with
  /// [instanceId] as adult (`is_adult = 1`).
  void ratchetInstanceAdultData(String instanceId, {DateTime? now}) {
    final timestamp = _isoNow(now);
    _manager.runInImmediateTransaction((database) {
      database.execute(
        '''
        UPDATE library_items
        SET is_adult = 1, updated_at = ?
        WHERE instance_id = ? AND is_adult = 0;
        ''',
        <Object?>[timestamp, instanceId],
      );
      database.execute(
        '''
        UPDATE media_requests
        SET is_adult = 1, updated_at = ?
        WHERE fulfillment_instance_id = ? AND is_adult = 0;
        ''',
        <Object?>[timestamp, instanceId],
      );
    });
  }

  List<MediaRequestRecord> listMediaRequests({
    required bool allowAdult,
    int? requestedByUserId,
    RequestStatus? status,
    int limit = 100,
    int offset = 0,
  }) {
    final clauses = <String>[];
    final arguments = <Object?>[];
    if (!allowAdult) {
      clauses.add('is_adult = 0');
    }
    if (requestedByUserId != null) {
      clauses.add('requested_by_user_id = ?');
      arguments.add(requestedByUserId);
    }
    if (status != null) {
      clauses.add('status = ?');
      arguments.add(status.wireValue);
    }
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
    arguments
      ..add(limit)
      ..add(offset);
    final rows = _database.select(
      'SELECT * FROM media_requests $where ORDER BY created_at DESC, id DESC LIMIT ? OFFSET ?;',
      arguments,
    );
    return rows.map(MediaRequestRecord.fromRow).toList(growable: false);
  }

  MediaRequestRecord updateMediaRequest(
    int requestId, {
    RequestStatus? status,
    String? fulfillmentInstanceId,
    String? remoteRequestId,
    double? progressPercent,
    String? stage,
    String? message,
    bool clearMessage = false,
    String? error,
    bool clearError = false,
    DateTime? now,
  }) {
    final timestamp = _isoNow(now);
    return _manager.runInImmediateTransaction((database) {
      final existing = _selectById(database, requestId);
      if (existing == null) {
        throw NotFoundError('Media request $requestId was not found.');
      }
      database.execute(
        '''
        UPDATE media_requests SET
          status = ?,
          fulfillment_instance_id = ?,
          remote_request_id = ?,
          progress_percent = ?,
          stage = ?,
          message = ?,
          error = ?,
          updated_at = ?
        WHERE id = ?;
        ''',
        <Object?>[
          (status ?? existing.status).wireValue,
          _normalizeOptional(fulfillmentInstanceId) ??
              existing.fulfillmentInstanceId,
          _normalizeOptional(remoteRequestId) ?? existing.remoteRequestId,
          progressPercent ?? existing.progressPercent,
          stage ?? existing.stage,
          clearMessage
              ? null
              : (_normalizeOptional(message) ?? existing.message),
          clearError ? null : (_normalizeOptional(error) ?? existing.error),
          timestamp,
          requestId,
        ],
      );
      return _selectById(database, requestId)!;
    });
  }

  QuotaUsageEventRecord recordQuotaEvent({
    required int userId,
    required MediaType mediaType,
    int? requestId,
    DateTime? now,
  }) {
    final createdAt = (now ?? DateTime.now()).toUtc();
    _database.execute(
      '''
      INSERT INTO quota_usage_events (user_id, media_type, request_id, created_at)
      VALUES (?, ?, ?, ?);
      ''',
      <Object?>[
        userId,
        mediaType.wireValue,
        requestId,
        formatSqliteUtcTimestamp(createdAt),
      ],
    );
    return QuotaUsageEventRecord(
      id: _database.lastInsertRowId,
      userId: userId,
      mediaType: mediaType,
      requestId: requestId,
      createdAt: createdAt,
    );
  }

  int countQuotaEventsSince(int userId, DateTime sinceUtc) {
    final rows = _database.select(
      '''
      SELECT COUNT(*) AS count FROM quota_usage_events
      WHERE user_id = ? AND created_at >= ?;
      ''',
      <Object?>[userId, formatSqliteUtcTimestamp(sinceUtc)],
    );
    return rows.first['count'] as int;
  }

  static MediaRequestRecord? _selectById(Database database, int requestId) {
    final rows = database.select(
      'SELECT * FROM media_requests WHERE id = ? LIMIT 1;',
      <Object?>[requestId],
    );
    return rows.isEmpty ? null : MediaRequestRecord.fromRow(rows.first);
  }

  static String _isoNow([DateTime? timestamp]) =>
      formatSqliteUtcTimestamp(timestamp ?? DateTime.now());

  static String _requireText(String value, String fieldName) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      throw ValidationError('$fieldName must not be empty.');
    }
    return trimmed;
  }

  static String? _normalizeOptional(String? value) {
    if (value == null) {
      return null;
    }
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
}
