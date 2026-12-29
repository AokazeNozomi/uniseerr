import 'package:meta/meta.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/media_identity.dart';
import 'uniseerr_models.dart';

/// Stored row from `blocklist_items`.
@immutable
final class BlocklistItemRecord {
  const BlocklistItemRecord({
    required this.mediaType,
    required this.providerId,
    required this.externalId,
    required this.title,
    required this.isAdult,
    this.reason,
    this.blockedByUserId,
    required this.createdAt,
  });

  factory BlocklistItemRecord.fromRow(Row row) {
    return BlocklistItemRecord(
      mediaType: MediaType.parse(row['media_type'] as String),
      providerId: row['provider_id'] as String,
      externalId: row['external_id'] as String,
      title: row['title'] as String,
      isAdult: (row['is_adult'] as int) != 0,
      reason: row['reason'] as String?,
      blockedByUserId: row['blocked_by_user_id'] as int?,
      createdAt: DateTime.parse(row['created_at'] as String).toUtc(),
    );
  }

  final MediaType mediaType;
  final String providerId;
  final String externalId;
  final String title;
  final bool isAdult;
  final String? reason;
  final int? blockedByUserId;
  final DateTime createdAt;

  CanonicalMediaId get mediaId => CanonicalMediaId(
    mediaType: mediaType,
    providerId: providerId,
    externalId: externalId,
  );
}

/// SQLite repository for `blocklist_items`.
final class BlocklistRepository {
  BlocklistRepository(this._manager);

  final SqliteDatabaseManager _manager;

  Database get _database => _manager.database;

  List<BlocklistItemRecord> listItems({
    required bool allowAdult,
    String? query,
    int limit = 200,
    int offset = 0,
  }) {
    final clauses = <String>[];
    final arguments = <Object?>[];
    if (!allowAdult) {
      clauses.add('is_adult = 0');
    }
    final trimmedQuery = query?.trim() ?? '';
    if (trimmedQuery.isNotEmpty) {
      final escaped = _escapeLikePattern(trimmedQuery.toLowerCase());
      final pattern = '%$escaped%';
      clauses.add(
        "(LOWER(title) LIKE ? ESCAPE '\\' "
        "OR LOWER(external_id) LIKE ? ESCAPE '\\' "
        "OR LOWER(provider_id) LIKE ? ESCAPE '\\' "
        "OR LOWER(COALESCE(reason, '')) LIKE ? ESCAPE '\\')",
      );
      arguments.addAll(<Object?>[pattern, pattern, pattern, pattern]);
    }
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
    arguments
      ..add(limit)
      ..add(offset);
    final rows = _database.select('''
      SELECT * FROM blocklist_items
      $where
      ORDER BY created_at DESC, media_type ASC, provider_id ASC, external_id ASC
      LIMIT ? OFFSET ?;
      ''', arguments);
    return rows.map(BlocklistItemRecord.fromRow).toList(growable: false);
  }

  BlocklistItemRecord? getItem(CanonicalMediaId mediaId) =>
      _selectById(_database, mediaId);

  bool isBlocklisted(CanonicalMediaId mediaId) {
    final rows = _database.select(
      '''
      SELECT 1 FROM blocklist_items
      WHERE media_type = ? AND provider_id = ? AND external_id = ?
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

  /// Inserts or updates a blocklisted title while enforcing monotonic
  /// `is_adult` ratcheting.
  BlocklistItemRecord upsertItem({
    required CanonicalMediaId mediaId,
    required String title,
    required bool isAdult,
    String? reason,
    int? blockedByUserId,
    DateTime? now,
  }) {
    final timestamp = sqliteUtcNow(now);
    return _manager.runInImmediateTransaction((database) {
      database.execute(
        '''
        INSERT INTO blocklist_items (
          media_type, provider_id, external_id, title, is_adult,
          reason, blocked_by_user_id, created_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT (media_type, provider_id, external_id) DO UPDATE SET
          title = excluded.title,
          is_adult = CASE
            WHEN blocklist_items.is_adult = 1 OR excluded.is_adult = 1 THEN 1
            ELSE 0
          END,
          reason = excluded.reason,
          blocked_by_user_id = excluded.blocked_by_user_id;
        ''',
        <Object?>[
          mediaId.mediaType.wireValue,
          mediaId.providerId,
          mediaId.externalId,
          requireNonEmptyText(title, 'title'),
          isAdult ? 1 : 0,
          normalizeOptionalText(reason),
          blockedByUserId,
          timestamp,
        ],
      );
      return _selectById(database, mediaId)!;
    });
  }

  /// Permanently marks a blocklist entry as adult (`is_adult = 1`).
  void ratchetItemAdult(CanonicalMediaId mediaId) {
    _database.execute(
      '''
      UPDATE blocklist_items
      SET is_adult = 1
      WHERE media_type = ? AND provider_id = ? AND external_id = ?;
      ''',
      <Object?>[
        mediaId.mediaType.wireValue,
        mediaId.providerId,
        mediaId.externalId,
      ],
    );
  }

  bool deleteItem(CanonicalMediaId mediaId) {
    _database.execute(
      '''
      DELETE FROM blocklist_items
      WHERE media_type = ? AND provider_id = ? AND external_id = ?;
      ''',
      <Object?>[
        mediaId.mediaType.wireValue,
        mediaId.providerId,
        mediaId.externalId,
      ],
    );
    return _database.updatedRows > 0;
  }

  static BlocklistItemRecord? _selectById(
    Database database,
    CanonicalMediaId mediaId,
  ) {
    final rows = database.select(
      '''
      SELECT * FROM blocklist_items
      WHERE media_type = ? AND provider_id = ? AND external_id = ?
      LIMIT 1;
      ''',
      <Object?>[
        mediaId.mediaType.wireValue,
        mediaId.providerId,
        mediaId.externalId,
      ],
    );
    return rows.isEmpty ? null : BlocklistItemRecord.fromRow(rows.first);
  }

  static String _escapeLikePattern(String value) {
    return value
        .replaceAll('\\', '\\\\')
        .replaceAll('%', '\\%')
        .replaceAll('_', '\\_');
  }
}
