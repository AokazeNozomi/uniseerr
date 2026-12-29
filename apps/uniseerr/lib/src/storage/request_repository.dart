import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/media_identity.dart';
import 'blocklist_repository.dart';
import 'issue_repository.dart';
import 'uniseerr_models.dart';

/// SQLite repository for media requests and rolling quota usage events.
final class RequestRepository {
  RequestRepository(this._manager);

  final SqliteDatabaseManager _manager;

  Database get _database => _manager.database;

  /// Atomically rejects duplicate active requests (failing closed with
  /// `adult_policy_denied` when the active match is adult and [allowAdult] is
  /// `false`), enforces [quotaLimit] (when [enforceQuota] is `true`), inserts a
  /// new media request, and records its quota usage event inside one
  /// `IMMEDIATE` transaction.
  MediaRequestRecord createMediaRequestWithQuota({
    required CanonicalMediaId mediaId,
    required String title,
    required bool isAdult,
    required bool allowAdult,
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
    Map<String, Object?> options = const <String, Object?>{},
    DateTime? now,
  }) {
    final createdAt = (now ?? DateTime.now()).toUtc();
    final timestamp = formatSqliteUtcTimestamp(createdAt);
    return _manager.runInImmediateTransaction((database) {
      final requestedIs4k = options['is4k'] == true;
      final activeRows = database.select(
        '''
        SELECT is_adult, options_json FROM media_requests
        WHERE media_type = ? AND provider_id = ? AND external_id = ?
          AND status IN (?, ?, ?, ?, ?)
        ORDER BY is_adult DESC;
        ''',
        <Object?>[
          mediaId.mediaType.wireValue,
          mediaId.providerId,
          mediaId.externalId,
          RequestStatus.pending.wireValue,
          RequestStatus.approved.wireValue,
          RequestStatus.submitted.wireValue,
          RequestStatus.downloading.wireValue,
          RequestStatus.processing.wireValue,
        ],
      );
      if (activeRows.isNotEmpty) {
        final hasAdultRow = activeRows.any(
          (row) => (row['is_adult'] as int) != 0,
        );
        if (hasAdultRow && !allowAdult) {
          throw const ForbiddenError(
            'Adult content is disabled for this account.',
            code: 'adult_policy_denied',
          );
        }
        final hasMatchingTier = activeRows.any((row) {
          final rawOptions = row['options_json'];
          if (rawOptions is! String || rawOptions.isEmpty) {
            return !requestedIs4k;
          }
          try {
            final decoded = jsonDecode(rawOptions);
            final rowIs4k = decoded is Map && decoded['is4k'] == true;
            return rowIs4k == requestedIs4k;
          } on FormatException {
            return !requestedIs4k;
          }
        });
        if (hasMatchingTier) {
          throw const ConflictError(
            'An active request for this media item already exists.',
            code: 'duplicate_active_request',
          );
        }
      }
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
          options_json, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        ''',
        <Object?>[
          mediaId.mediaType.wireValue,
          mediaId.providerId,
          mediaId.externalId,
          requireNonEmptyText(title, 'title'),
          isAdult ? 1 : 0,
          requestedByUserId,
          status.wireValue,
          normalizeOptionalText(fulfillmentInstanceId),
          normalizeOptionalText(remoteRequestId),
          progressPercent,
          stage,
          normalizeOptionalText(message),
          normalizeOptionalText(error),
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
    final timestamp = sqliteUtcNow(now);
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
    Map<String, Object?> options = const <String, Object?>{},
    DateTime? now,
  }) {
    final timestamp = sqliteUtcNow(now);
    _database.execute(
      '''
      INSERT INTO media_requests (
        media_type, provider_id, external_id, title, is_adult,
        requested_by_user_id, status, fulfillment_instance_id,
        remote_request_id, progress_percent, stage, message, error,
        options_json, created_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
      ''',
      <Object?>[
        mediaId.mediaType.wireValue,
        mediaId.providerId,
        mediaId.externalId,
        requireNonEmptyText(title, 'title'),
        isAdult ? 1 : 0,
        requestedByUserId,
        status.wireValue,
        normalizeOptionalText(fulfillmentInstanceId),
        normalizeOptionalText(remoteRequestId),
        progressPercent,
        stage,
        normalizeOptionalText(message),
        normalizeOptionalText(error),
        jsonEncode(options),
        timestamp,
        timestamp,
      ],
    );
    return getMediaRequestById(_database.lastInsertRowId)!;
  }

  MediaRequestRecord? getMediaRequestById(int requestId) =>
      _selectById(_database, requestId);

  /// Deletes a media request row by [requestId]. Any linked
  /// `quota_usage_events.request_id` is set to `NULL` by the schema FK,
  /// preserving rolling quota history.
  void deleteMediaRequest(int requestId) {
    _database.execute('DELETE FROM media_requests WHERE id = ?;', <Object?>[
      requestId,
    ]);
  }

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

  /// Returns the latest active request (`pending`, `approved`, `submitted`,
  /// `downloading`, or `processing`) for [mediaId], enforcing `is_adult = 0`
  /// when [allowAdult] is `false`.
  MediaRequestRecord? findActiveRequestForMedia(
    CanonicalMediaId mediaId, {
    required bool allowAdult,
    bool? is4k,
  }) {
    final adultClause = allowAdult ? '' : ' AND is_adult = 0';
    final rows = _database.select(
      '''
      SELECT * FROM media_requests
      WHERE media_type = ? AND provider_id = ? AND external_id = ?
        AND status IN (?, ?, ?, ?, ?)$adultClause
      ORDER BY id DESC${is4k == null ? '\n      LIMIT 1' : ''};
      ''',
      <Object?>[
        mediaId.mediaType.wireValue,
        mediaId.providerId,
        mediaId.externalId,
        RequestStatus.pending.wireValue,
        RequestStatus.approved.wireValue,
        RequestStatus.submitted.wireValue,
        RequestStatus.downloading.wireValue,
        RequestStatus.processing.wireValue,
      ],
    );
    if (rows.isEmpty) {
      return null;
    }
    if (is4k == null) {
      return MediaRequestRecord.fromRow(rows.first);
    }
    for (final row in rows) {
      final record = MediaRequestRecord.fromRow(row);
      if ((record.options['is4k'] == true) == is4k) {
        return record;
      }
    }
    return null;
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

  /// Returns the subset of [mediaIds] that have at least one adult request.
  Set<CanonicalMediaId> findAdultRequestMediaIds(
    Iterable<CanonicalMediaId> mediaIds,
  ) {
    final unique = mediaIds.toSet().toList(growable: false);
    if (unique.isEmpty) {
      return const <CanonicalMediaId>{};
    }
    final found = <CanonicalMediaId>{};
    const chunkSize = 200;
    for (var start = 0; start < unique.length; start += chunkSize) {
      final end = start + chunkSize < unique.length
          ? start + chunkSize
          : unique.length;
      final chunk = unique.sublist(start, end);
      final tuples = List<String>.filled(chunk.length, '(?, ?, ?)').join(', ');
      final arguments = <Object?>[
        for (final id in chunk) ...<Object?>[
          id.mediaType.wireValue,
          id.providerId,
          id.externalId,
        ],
      ];
      final rows = _database.select('''
        SELECT DISTINCT media_type, provider_id, external_id FROM media_requests
        WHERE is_adult = 1
          AND (media_type, provider_id, external_id) IN ($tuples);
        ''', arguments);
      for (final row in rows) {
        found.add(
          CanonicalMediaId(
            mediaType: MediaType.parse(row['media_type'] as String),
            providerId: row['provider_id'] as String,
            externalId: row['external_id'] as String,
          ),
        );
      }
    }
    return found;
  }

  /// Batch-loads the latest active request (`pending`, `approved`, `submitted`,
  /// `downloading`, or `processing`) per media ID in [mediaIds], enforcing
  /// `is_adult = 0` when [allowAdult] is `false`.
  Map<CanonicalMediaId, MediaRequestRecord> findActiveRequestsByMediaIds(
    Iterable<CanonicalMediaId> mediaIds, {
    required bool allowAdult,
  }) {
    final unique = mediaIds.toSet().toList(growable: false);
    if (unique.isEmpty) {
      return const <CanonicalMediaId, MediaRequestRecord>{};
    }
    final result = <CanonicalMediaId, MediaRequestRecord>{};
    final adultClause = allowAdult ? '' : ' AND is_adult = 0';
    const chunkSize = 200;
    for (var start = 0; start < unique.length; start += chunkSize) {
      final end = start + chunkSize < unique.length
          ? start + chunkSize
          : unique.length;
      final chunk = unique.sublist(start, end);
      final tuples = List<String>.filled(chunk.length, '(?, ?, ?)').join(', ');
      final arguments = <Object?>[
        RequestStatus.pending.wireValue,
        RequestStatus.approved.wireValue,
        RequestStatus.submitted.wireValue,
        RequestStatus.downloading.wireValue,
        RequestStatus.processing.wireValue,
        for (final id in chunk) ...<Object?>[
          id.mediaType.wireValue,
          id.providerId,
          id.externalId,
        ],
      ];
      final rows = _database.select('''
        SELECT * FROM media_requests
        WHERE status IN (?, ?, ?, ?, ?)$adultClause
          AND (media_type, provider_id, external_id) IN ($tuples)
        ORDER BY id DESC;
        ''', arguments);
      for (final row in rows) {
        final record = MediaRequestRecord.fromRow(row);
        result.putIfAbsent(record.mediaId, () => record);
      }
    }
    return result;
  }

  /// Permanently marks a media request as adult (`is_adult = 1`).
  void ratchetRequestAdult(int requestId, {DateTime? now}) {
    _database.execute(
      '''
      UPDATE media_requests
      SET is_adult = 1, updated_at = ?
      WHERE id = ?;
      ''',
      <Object?>[sqliteUtcNow(now), requestId],
    );
  }

  /// Permanently marks all library items, media requests (including unassigned
  /// requests whose `options_json.targetInstanceId` matches [instanceId]),
  /// matching issues, and matching blocklist entries associated with
  /// [instanceId] as adult (`is_adult = 1`).
  ///
  /// Returns the distinct canonical media IDs associated with [instanceId] so
  /// callers can ratchet corresponding cover cache entries.
  List<CanonicalMediaId> ratchetInstanceAdultData(
    String instanceId, {
    DateTime? now,
  }) {
    final timestamp = sqliteUtcNow(now);
    return _manager.runInImmediateTransaction((database) {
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
        WHERE (
          fulfillment_instance_id = ?
          OR (
            fulfillment_instance_id IS NULL
            AND json_valid(options_json)
            AND json_extract(options_json, '\$.targetInstanceId') = ?
          )
        )
          AND is_adult = 0;
        ''',
        <Object?>[timestamp, instanceId, instanceId],
      );
      final affectedRows = database.select(
        '''
        SELECT DISTINCT media_type, provider_id, external_id FROM library_items
        WHERE instance_id = ?
        UNION
        SELECT DISTINCT media_type, provider_id, external_id FROM media_requests
        WHERE fulfillment_instance_id = ?
          OR (
            fulfillment_instance_id IS NULL
            AND json_valid(options_json)
            AND json_extract(options_json, '\$.targetInstanceId') = ?
          );
        ''',
        <Object?>[instanceId, instanceId, instanceId],
      );
      final affectedMediaIds = <CanonicalMediaId>[
        for (final row in affectedRows)
          CanonicalMediaId(
            mediaType: MediaType.parse(row['media_type'] as String),
            providerId: row['provider_id'] as String,
            externalId: row['external_id'] as String,
          ),
      ];
      IssueRepository.ratchetMediaIdsInTransaction(
        database,
        affectedMediaIds,
        timestamp,
      );
      BlocklistRepository.ratchetMediaIdsInTransaction(
        database,
        affectedMediaIds,
      );
      return affectedMediaIds;
    });
  }

  /// Lists all active media requests for [mediaId] without a row cap,
  /// enforcing `is_adult = 0` when [allowAdult] is `false`.
  List<MediaRequestRecord> listActiveRequestsForMedia(
    CanonicalMediaId mediaId, {
    required bool allowAdult,
  }) {
    final adultClause = allowAdult ? '' : ' AND is_adult = 0';
    final rows = _database.select(
      '''
      SELECT * FROM media_requests
      WHERE media_type = ? AND provider_id = ? AND external_id = ?
        AND status IN (?, ?, ?, ?, ?)$adultClause
      ORDER BY id DESC;
      ''',
      <Object?>[
        mediaId.mediaType.wireValue,
        mediaId.providerId,
        mediaId.externalId,
        RequestStatus.pending.wireValue,
        RequestStatus.approved.wireValue,
        RequestStatus.submitted.wireValue,
        RequestStatus.downloading.wireValue,
        RequestStatus.processing.wireValue,
      ],
    );
    return rows.map(MediaRequestRecord.fromRow).toList(growable: false);
  }

  /// Lists all active media requests eligible for background polling or
  /// ownership reconciliation without a row cap.
  List<MediaRequestRecord> listActiveMediaRequests() {
    final rows = _database.select(
      '''
      SELECT * FROM media_requests
      WHERE status IN (?, ?, ?, ?)
      ORDER BY id ASC;
      ''',
      <Object?>[
        RequestStatus.approved.wireValue,
        RequestStatus.submitted.wireValue,
        RequestStatus.downloading.wireValue,
        RequestStatus.processing.wireValue,
      ],
    );
    return rows.map(MediaRequestRecord.fromRow).toList(growable: false);
  }

  static (String, List<Object?>) _buildMediaRequestsWhereClause({
    required bool allowAdult,
    int? requestedByUserId,
    RequestStatus? status,
    Iterable<RequestStatus>? statuses,
    String? query,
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
    } else if (statuses != null) {
      final list = statuses.toList(growable: false);
      if (list.isEmpty) {
        clauses.add('1 = 0');
      } else {
        final placeholders = List<String>.filled(list.length, '?').join(', ');
        clauses.add('status IN ($placeholders)');
        arguments.addAll(list.map((entry) => entry.wireValue));
      }
    }
    final trimmedQuery = query?.trim() ?? '';
    if (trimmedQuery.isNotEmpty) {
      final escaped = escapeSqlLikePattern(trimmedQuery.toLowerCase());
      final pattern = '%$escaped%';
      clauses.add(
        "(LOWER(title) LIKE ? ESCAPE '\\' "
        "OR LOWER(provider_id) LIKE ? ESCAPE '\\' "
        "OR LOWER(external_id) LIKE ? ESCAPE '\\')",
      );
      arguments.addAll(<Object?>[pattern, pattern, pattern]);
    }
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
    return (where, arguments);
  }

  int countMediaRequests({
    required bool allowAdult,
    int? requestedByUserId,
    RequestStatus? status,
    Iterable<RequestStatus>? statuses,
    String? query,
  }) {
    final (where, arguments) = _buildMediaRequestsWhereClause(
      allowAdult: allowAdult,
      requestedByUserId: requestedByUserId,
      status: status,
      statuses: statuses,
      query: query,
    );
    final rows = _database.select(
      'SELECT COUNT(*) AS count FROM media_requests $where;',
      arguments,
    );
    return rows.first['count'] as int;
  }

  List<MediaRequestRecord> listMediaRequests({
    required bool allowAdult,
    int? requestedByUserId,
    RequestStatus? status,
    Iterable<RequestStatus>? statuses,
    String? query,
    int limit = 100,
    int offset = 0,
  }) {
    final (where, arguments) = _buildMediaRequestsWhereClause(
      allowAdult: allowAdult,
      requestedByUserId: requestedByUserId,
      status: status,
      statuses: statuses,
      query: query,
    );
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
    Map<String, Object?>? options,
    DateTime? now,
  }) {
    final timestamp = sqliteUtcNow(now);
    return _manager.runInImmediateTransaction((database) {
      final existing = _selectById(database, requestId);
      if (existing == null) {
        throw NotFoundError('Media request $requestId was not found.');
      }
      return _applyUpdate(
        database,
        existing,
        status: status,
        fulfillmentInstanceId: fulfillmentInstanceId,
        remoteRequestId: remoteRequestId,
        progressPercent: progressPercent,
        stage: stage,
        message: message,
        clearMessage: clearMessage,
        error: error,
        clearError: clearError,
        options: options,
        timestamp: timestamp,
      );
    });
  }

  /// Atomically updates request [requestId] inside an `IMMEDIATE` transaction
  /// only when [predicate] returns `true` for the current stored record.
  ///
  /// Returns the updated record, or `null` when the row is missing or rejected
  /// by [predicate].
  MediaRequestRecord? transitionIfAccepted(
    int requestId, {
    required bool Function(MediaRequestRecord current) predicate,
    RequestStatus? status,
    String? fulfillmentInstanceId,
    bool clearFulfillmentInstanceId = false,
    String? remoteRequestId,
    double? progressPercent,
    String? stage,
    String? message,
    bool clearMessage = false,
    String? error,
    bool clearError = false,
    Map<String, Object?>? options,
    Map<String, Object?> Function(MediaRequestRecord current)? optionsTransform,
    bool ratchetAdult = false,
    DateTime? now,
  }) {
    final timestamp = sqliteUtcNow(now);
    return _manager.runInImmediateTransaction((database) {
      final existing = _selectById(database, requestId);
      if (existing == null || !predicate(existing)) {
        return null;
      }
      return _applyUpdate(
        database,
        existing,
        status: status,
        fulfillmentInstanceId: fulfillmentInstanceId,
        clearFulfillmentInstanceId: clearFulfillmentInstanceId,
        remoteRequestId: remoteRequestId,
        progressPercent: progressPercent,
        stage: stage,
        message: message,
        clearMessage: clearMessage,
        error: error,
        clearError: clearError,
        options: options,
        optionsTransform: optionsTransform,
        ratchetAdult: ratchetAdult,
        timestamp: timestamp,
      );
    });
  }

  static MediaRequestRecord _applyUpdate(
    Database database,
    MediaRequestRecord existing, {
    RequestStatus? status,
    String? fulfillmentInstanceId,
    bool clearFulfillmentInstanceId = false,
    String? remoteRequestId,
    double? progressPercent,
    String? stage,
    String? message,
    bool clearMessage = false,
    String? error,
    bool clearError = false,
    Map<String, Object?>? options,
    Map<String, Object?> Function(MediaRequestRecord current)? optionsTransform,
    bool ratchetAdult = false,
    required String timestamp,
  }) {
    final nextFulfillmentInstanceId = clearFulfillmentInstanceId
        ? null
        : (fulfillmentInstanceId != null
              ? requireNonEmptyText(
                  fulfillmentInstanceId,
                  'fulfillmentInstanceId',
                )
              : existing.fulfillmentInstanceId);
    final nextOptions = optionsTransform != null
        ? optionsTransform(existing)
        : (options ?? existing.options);
    final nextIsAdult = ratchetAdult || existing.isAdult;
    database.execute(
      '''
      UPDATE media_requests SET
        is_adult = ?,
        status = ?,
        fulfillment_instance_id = ?,
        remote_request_id = ?,
        progress_percent = ?,
        stage = ?,
        message = ?,
        error = ?,
        options_json = ?,
        updated_at = ?
      WHERE id = ?;
      ''',
      <Object?>[
        nextIsAdult ? 1 : 0,
        (status ?? existing.status).wireValue,
        nextFulfillmentInstanceId,
        remoteRequestId != null
            ? requireNonEmptyText(remoteRequestId, 'remoteRequestId')
            : existing.remoteRequestId,
        progressPercent ?? existing.progressPercent,
        stage != null ? requireNonEmptyText(stage, 'stage') : existing.stage,
        clearMessage
            ? null
            : (message != null
                  ? requireNonEmptyText(message, 'message')
                  : existing.message),
        clearError
            ? null
            : (error != null
                  ? requireNonEmptyText(error, 'error')
                  : existing.error),
        jsonEncode(nextOptions),
        timestamp,
        existing.id,
      ],
    );
    return _selectById(database, existing.id)!;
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
}
