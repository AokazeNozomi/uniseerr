import 'package:sqlite3/sqlite3.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/media_identity.dart';
import 'uniseerr_models.dart';

/// SQLite repository for automated watch rules and adult-revocation pausing.
final class WatchRuleRepository {
  WatchRuleRepository(this._manager);

  final SqliteDatabaseManager _manager;

  Database get _database => _manager.database;

  WatchRuleRecord createWatchRule({
    required int userId,
    required String name,
    required MediaType mediaType,
    required String providerId,
    required String query,
    int maxPages = 3,
    bool isAdult = false,
    bool autoRequest = false,
    bool enabled = true,
    DateTime? now,
  }) {
    if (maxPages < 1) {
      throw const ValidationError('maxPages must be at least 1.');
    }
    final timestamp = sqliteUtcNow(now);
    _database.execute(
      '''
      INSERT INTO watch_rules (
        user_id, name, media_type, provider_id, query, max_pages,
        is_adult, auto_request, enabled, auto_paused, last_checked_at, created_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0, NULL, ?, ?);
      ''',
      <Object?>[
        userId,
        requireNonEmptyText(name, 'name'),
        mediaType.wireValue,
        requireNonEmptyText(providerId, 'providerId').toLowerCase(),
        requireNonEmptyText(query, 'query'),
        maxPages,
        isAdult ? 1 : 0,
        autoRequest ? 1 : 0,
        enabled ? 1 : 0,
        timestamp,
        timestamp,
      ],
    );
    return getWatchRuleById(_database.lastInsertRowId)!;
  }

  WatchRuleRecord? getWatchRuleById(int ruleId) {
    final rows = _database.select(
      'SELECT * FROM watch_rules WHERE id = ? LIMIT 1;',
      <Object?>[ruleId],
    );
    return rows.isEmpty ? null : WatchRuleRecord.fromRow(rows.first);
  }

  /// Updates mutable fields on watch rule [id], returning `null` if it does not
  /// exist.
  WatchRuleRecord? updateWatchRule(
    int id, {
    String? name,
    String? query,
    int? maxPages,
    bool? isAdult,
    bool? autoRequest,
    bool? enabled,
    bool? autoPaused,
    bool resetLastChecked = false,
    DateTime? now,
  }) {
    if (maxPages != null && maxPages < 1) {
      throw const ValidationError('maxPages must be at least 1.');
    }
    final timestamp = sqliteUtcNow(now);
    return _manager.runInImmediateTransaction((database) {
      final rows = database.select(
        'SELECT * FROM watch_rules WHERE id = ? LIMIT 1;',
        <Object?>[id],
      );
      if (rows.isEmpty) {
        return null;
      }
      final existing = WatchRuleRecord.fromRow(rows.first);
      final existingLastCheckedAt = rows.first['last_checked_at'];
      database.execute(
        '''
        UPDATE watch_rules SET
          name = ?,
          query = ?,
          max_pages = ?,
          is_adult = ?,
          auto_request = ?,
          enabled = ?,
          auto_paused = ?,
          last_checked_at = ?,
          updated_at = ?
        WHERE id = ?;
        ''',
        <Object?>[
          name != null ? requireNonEmptyText(name, 'name') : existing.name,
          query != null ? requireNonEmptyText(query, 'query') : existing.query,
          maxPages ?? existing.maxPages,
          (isAdult ?? existing.isAdult) ? 1 : 0,
          (autoRequest ?? existing.autoRequest) ? 1 : 0,
          (enabled ?? existing.enabled) ? 1 : 0,
          (autoPaused ?? existing.autoPaused) ? 1 : 0,
          resetLastChecked ? null : existingLastCheckedAt,
          timestamp,
          id,
        ],
      );
      final updatedRows = database.select(
        'SELECT * FROM watch_rules WHERE id = ? LIMIT 1;',
        <Object?>[id],
      );
      return WatchRuleRecord.fromRow(updatedRows.first);
    });
  }

  /// Returns all enabled, non-paused watch rules eligible for scheduled runs.
  List<WatchRuleRecord> listScheduledCandidateRules() {
    final rows = _database.select(
      'SELECT * FROM watch_rules WHERE enabled = 1 AND auto_paused = 0 ORDER BY id ASC;',
    );
    return rows.map(WatchRuleRecord.fromRow).toList(growable: false);
  }

  /// Returns candidates from [candidates] that are not yet recorded in
  /// `watch_rule_matches` for [ruleId], deduplicating within [candidates].
  List<WatchRuleMatchCandidate> filterUnseenMatches(
    int ruleId,
    List<WatchRuleMatchCandidate> candidates,
  ) {
    if (candidates.isEmpty) {
      return const <WatchRuleMatchCandidate>[];
    }
    final seenInBatch = <String>{};
    final unseen = <WatchRuleMatchCandidate>[];
    for (final candidate in candidates) {
      final providerId = candidate.providerId.trim().toLowerCase();
      final externalId = candidate.externalId.trim();
      final key =
          '${candidate.mediaType.wireValue}\x00$providerId\x00$externalId';
      if (!seenInBatch.add(key)) {
        continue;
      }
      final existing = _database.select(
        '''
        SELECT 1 FROM watch_rule_matches
        WHERE rule_id = ? AND media_type = ? AND provider_id = ? AND external_id = ?
        LIMIT 1;
        ''',
        <Object?>[
          ruleId,
          candidate.mediaType.wireValue,
          providerId,
          externalId,
        ],
      );
      if (existing.isEmpty) {
        unseen.add(candidate);
      }
    }
    return unseen;
  }

  /// Atomically records [candidates] for [ruleId] using `INSERT OR IGNORE` and
  /// returns only matches that were newly inserted.
  List<WatchRuleMatchCandidate> recordNewMatches(
    int ruleId,
    List<WatchRuleMatchCandidate> candidates, {
    DateTime? now,
  }) {
    if (candidates.isEmpty) {
      return const <WatchRuleMatchCandidate>[];
    }
    final timestamp = sqliteUtcNow(now);
    return _manager.runInImmediateTransaction((database) {
      final ruleExists = database.select(
        'SELECT 1 FROM watch_rules WHERE id = ? LIMIT 1;',
        <Object?>[ruleId],
      );
      if (ruleExists.isEmpty) {
        return const <WatchRuleMatchCandidate>[];
      }
      final newlySeen = <WatchRuleMatchCandidate>[];
      for (final candidate in candidates) {
        database.execute(
          '''
          INSERT OR IGNORE INTO watch_rule_matches (
            rule_id, media_type, provider_id, external_id, title, seen_at
          ) VALUES (?, ?, ?, ?, ?, ?);
          ''',
          <Object?>[
            ruleId,
            candidate.mediaType.wireValue,
            candidate.providerId.trim().toLowerCase(),
            candidate.externalId.trim(),
            candidate.title.trim().isEmpty
                ? candidate.externalId.trim()
                : candidate.title.trim(),
            timestamp,
          ],
        );
        if (database.updatedRows > 0) {
          newlySeen.add(candidate);
        }
      }
      return newlySeen;
    });
  }

  /// Updates `last_checked_at` and `updated_at` on watch rule [id].
  void touchWatchRuleChecked(int id, DateTime checkedAt) {
    final timestamp = formatSqliteUtcTimestamp(checkedAt);
    _database.execute(
      '''
      UPDATE watch_rules
      SET last_checked_at = ?, updated_at = ?
      WHERE id = ?;
      ''',
      <Object?>[timestamp, timestamp, id],
    );
  }

  List<WatchRuleRecord> listWatchRules({
    int? userId,
    bool? allowAdult,
    bool? enabledOnly,
  }) {
    final clauses = <String>[];
    final arguments = <Object?>[];
    if (userId != null) {
      clauses.add('user_id = ?');
      arguments.add(userId);
    }
    if (allowAdult == false) {
      clauses.add('is_adult = 0');
    }
    if (enabledOnly == true) {
      clauses.add('enabled = 1');
    }
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
    final rows = _database.select(
      'SELECT * FROM watch_rules $where ORDER BY id ASC;',
      arguments,
    );
    return rows.map(WatchRuleRecord.fromRow).toList(growable: false);
  }

  /// Disables and flags all enabled adult watch rules belonging to [userId].
  int pauseAdultRulesForUser(int userId, {DateTime? now}) {
    return pauseAdultRulesInTransaction(_database, userId, sqliteUtcNow(now));
  }

  /// Transaction helper pausing enabled adult watch rules for [userId].
  static int pauseAdultRulesInTransaction(
    Database database,
    int userId,
    String timestamp,
  ) {
    database.execute(
      '''
      UPDATE watch_rules
      SET enabled = 0, auto_paused = 1, updated_at = ?
      WHERE user_id = ? AND is_adult = 1 AND enabled = 1;
      ''',
      <Object?>[timestamp, userId],
    );
    return database.updatedRows;
  }

  /// Disables and flags all enabled adult watch rules globally when server
  /// adult content access is revoked.
  int pauseAllAdultRules({DateTime? now}) {
    _database.execute(
      '''
      UPDATE watch_rules
      SET enabled = 0, auto_paused = 1, updated_at = ?
      WHERE is_adult = 1 AND enabled = 1;
      ''',
      <Object?>[sqliteUtcNow(now)],
    );
    return _database.updatedRows;
  }

  bool deleteWatchRule(int ruleId, {int? userId}) {
    if (userId != null) {
      _database.execute(
        'DELETE FROM watch_rules WHERE id = ? AND user_id = ?;',
        <Object?>[ruleId, userId],
      );
    } else {
      _database.execute('DELETE FROM watch_rules WHERE id = ?;', <Object?>[
        ruleId,
      ]);
    }
    return _database.updatedRows > 0;
  }
}
