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
    bool enabled = true,
    DateTime? now,
  }) {
    if (maxPages < 1) {
      throw const ValidationError('maxPages must be at least 1.');
    }
    final timestamp = _isoNow(now);
    _database.execute(
      '''
      INSERT INTO watch_rules (
        user_id, name, media_type, provider_id, query, max_pages,
        is_adult, enabled, auto_paused, last_checked_at, created_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, NULL, ?, ?);
      ''',
      <Object?>[
        userId,
        _requireText(name, 'name'),
        mediaType.wireValue,
        _requireText(providerId, 'providerId').toLowerCase(),
        _requireText(query, 'query'),
        maxPages,
        isAdult ? 1 : 0,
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
    bool? enabled,
    bool? autoPaused,
    DateTime? now,
  }) {
    if (maxPages != null && maxPages < 1) {
      throw const ValidationError('maxPages must be at least 1.');
    }
    final timestamp = _isoNow(now);
    return _manager.runInImmediateTransaction((database) {
      final rows = database.select(
        'SELECT * FROM watch_rules WHERE id = ? LIMIT 1;',
        <Object?>[id],
      );
      if (rows.isEmpty) {
        return null;
      }
      final existing = WatchRuleRecord.fromRow(rows.first);
      database.execute(
        '''
        UPDATE watch_rules SET
          name = ?,
          query = ?,
          max_pages = ?,
          is_adult = ?,
          enabled = ?,
          auto_paused = ?,
          updated_at = ?
        WHERE id = ?;
        ''',
        <Object?>[
          name != null ? _requireText(name, 'name') : existing.name,
          query != null ? _requireText(query, 'query') : existing.query,
          maxPages ?? existing.maxPages,
          (isAdult ?? existing.isAdult) ? 1 : 0,
          (enabled ?? existing.enabled) ? 1 : 0,
          (autoPaused ?? existing.autoPaused) ? 1 : 0,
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

  /// Updates `last_checked_at` and `updated_at` on watch rule [id].
  void touchWatchRuleChecked(int id, DateTime checkedAt) {
    final timestamp = checkedAt.toUtc().toIso8601String();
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
    return pauseAdultRulesInTransaction(_database, userId, _isoNow(now));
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
      <Object?>[_isoNow(now)],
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

  static String _isoNow([DateTime? timestamp]) =>
      (timestamp ?? DateTime.now()).toUtc().toIso8601String();

  static String _requireText(String value, String fieldName) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      throw ValidationError('$fieldName must not be empty.');
    }
    return trimmed;
  }
}
