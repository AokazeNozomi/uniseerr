import 'package:meta/meta.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/media_identity.dart';
import 'uniseerr_models.dart';

/// Issue categories permitted by the `media_issues` schema check constraint.
enum IssueType {
  video('video'),
  audio('audio'),
  subtitles('subtitles'),
  other('other');

  const IssueType(this.wireValue);

  final String wireValue;

  static IssueType parse(String rawValue) {
    final normalized = rawValue.trim().toLowerCase();
    for (final type in IssueType.values) {
      if (type.wireValue == normalized) {
        return type;
      }
    }
    throw FormatException('Unknown issue type "$rawValue".');
  }
}

/// Lifecycle statuses permitted by the `media_issues` schema check constraint.
enum IssueStatus {
  open('open'),
  resolved('resolved');

  const IssueStatus(this.wireValue);

  final String wireValue;

  static IssueStatus parse(String rawValue) {
    final normalized = rawValue.trim().toLowerCase();
    for (final status in IssueStatus.values) {
      if (status.wireValue == normalized) {
        return status;
      }
    }
    throw FormatException('Unknown issue status "$rawValue".');
  }
}

/// Stored row from `media_issues`.
@immutable
final class MediaIssueRecord {
  const MediaIssueRecord({
    required this.id,
    required this.mediaType,
    required this.providerId,
    required this.externalId,
    required this.title,
    required this.isAdult,
    required this.issueType,
    required this.status,
    this.problemSeason,
    this.problemEpisode,
    this.createdByUserId,
    this.resolvedByUserId,
    required this.createdAt,
    required this.updatedAt,
    this.resolvedAt,
  });

  factory MediaIssueRecord.fromRow(Row row) {
    final rawResolvedAt = row['resolved_at'] as String?;
    return MediaIssueRecord(
      id: row['id'] as int,
      mediaType: MediaType.parse(row['media_type'] as String),
      providerId: row['provider_id'] as String,
      externalId: row['external_id'] as String,
      title: row['title'] as String,
      isAdult: (row['is_adult'] as int) != 0,
      issueType: IssueType.parse(row['issue_type'] as String),
      status: IssueStatus.parse(row['status'] as String),
      problemSeason: row['problem_season'] as int?,
      problemEpisode: row['problem_episode'] as int?,
      createdByUserId: row['created_by_user_id'] as int?,
      resolvedByUserId: row['resolved_by_user_id'] as int?,
      createdAt: DateTime.parse(row['created_at'] as String).toUtc(),
      updatedAt: DateTime.parse(row['updated_at'] as String).toUtc(),
      resolvedAt: rawResolvedAt != null
          ? DateTime.parse(rawResolvedAt).toUtc()
          : null,
    );
  }

  final int id;
  final MediaType mediaType;
  final String providerId;
  final String externalId;
  final String title;
  final bool isAdult;
  final IssueType issueType;
  final IssueStatus status;
  final int? problemSeason;
  final int? problemEpisode;
  final int? createdByUserId;
  final int? resolvedByUserId;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? resolvedAt;

  CanonicalMediaId get mediaId => CanonicalMediaId(
    mediaType: mediaType,
    providerId: providerId,
    externalId: externalId,
  );
}

/// Stored row from `media_issue_comments`.
@immutable
final class MediaIssueCommentRecord {
  const MediaIssueCommentRecord({
    required this.id,
    required this.issueId,
    this.userId,
    required this.message,
    required this.createdAt,
  });

  factory MediaIssueCommentRecord.fromRow(Row row) {
    return MediaIssueCommentRecord(
      id: row['id'] as int,
      issueId: row['issue_id'] as int,
      userId: row['user_id'] as int?,
      message: row['message'] as String,
      createdAt: DateTime.parse(row['created_at'] as String).toUtc(),
    );
  }

  final int id;
  final int issueId;
  final int? userId;
  final String message;
  final DateTime createdAt;
}

/// SQLite repository for `media_issues` and `media_issue_comments`.
final class IssueRepository {
  IssueRepository(this._manager);

  final SqliteDatabaseManager _manager;

  Database get _database => _manager.database;

  /// Creates an issue and its initial comment atomically inside one
  /// `IMMEDIATE` transaction.
  ({MediaIssueRecord issue, MediaIssueCommentRecord comment})
  createIssueWithComment({
    required CanonicalMediaId mediaId,
    required String title,
    required bool isAdult,
    required IssueType issueType,
    int? problemSeason,
    int? problemEpisode,
    required int createdByUserId,
    required String message,
    DateTime? now,
  }) {
    final timestamp = sqliteUtcNow(now);
    return _manager.runInImmediateTransaction((database) {
      database.execute(
        '''
        INSERT INTO media_issues (
          media_type, provider_id, external_id, title, is_adult,
          issue_type, status, problem_season, problem_episode,
          created_by_user_id, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        ''',
        <Object?>[
          mediaId.mediaType.wireValue,
          mediaId.providerId,
          mediaId.externalId,
          requireNonEmptyText(title, 'title'),
          isAdult ? 1 : 0,
          issueType.wireValue,
          IssueStatus.open.wireValue,
          problemSeason,
          problemEpisode,
          createdByUserId,
          timestamp,
          timestamp,
        ],
      );
      final issueId = database.lastInsertRowId;
      database.execute(
        '''
        INSERT INTO media_issue_comments (issue_id, user_id, message, created_at)
        VALUES (?, ?, ?, ?);
        ''',
        <Object?>[
          issueId,
          createdByUserId,
          requireNonEmptyText(message, 'message'),
          timestamp,
        ],
      );
      final commentId = database.lastInsertRowId;
      return (
        issue: _selectIssueById(database, issueId)!,
        comment: _selectCommentById(database, commentId)!,
      );
    });
  }

  MediaIssueRecord? getIssueById(int issueId) =>
      _selectIssueById(_database, issueId);

  static (String, List<Object?>) _buildIssuesWhereClause({
    required bool allowAdult,
    int? createdByUserId,
    IssueStatus? status,
    IssueType? issueType,
    String? query,
  }) {
    final clauses = <String>[];
    final arguments = <Object?>[];
    if (!allowAdult) {
      clauses.add('is_adult = 0');
    }
    if (createdByUserId != null) {
      clauses.add('created_by_user_id = ?');
      arguments.add(createdByUserId);
    }
    if (status != null) {
      clauses.add('status = ?');
      arguments.add(status.wireValue);
    }
    if (issueType != null) {
      clauses.add('issue_type = ?');
      arguments.add(issueType.wireValue);
    }
    final trimmedQuery = query?.trim() ?? '';
    if (trimmedQuery.isNotEmpty) {
      final escaped = escapeSqlLikePattern(trimmedQuery.toLowerCase());
      final pattern = '%$escaped%';
      clauses.add(
        "(LOWER(title) LIKE ? ESCAPE '\\' "
        "OR LOWER(provider_id) LIKE ? ESCAPE '\\' "
        "OR LOWER(external_id) LIKE ? ESCAPE '\\' "
        'OR EXISTS ('
        'SELECT 1 FROM media_issue_comments '
        'WHERE media_issue_comments.issue_id = media_issues.id '
        "AND LOWER(media_issue_comments.message) LIKE ? ESCAPE '\\'"
        '))',
      );
      arguments.addAll(<Object?>[pattern, pattern, pattern, pattern]);
    }
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
    return (where, arguments);
  }

  int countIssues({
    required bool allowAdult,
    int? createdByUserId,
    IssueStatus? status,
    IssueType? issueType,
    String? query,
  }) {
    final (where, arguments) = _buildIssuesWhereClause(
      allowAdult: allowAdult,
      createdByUserId: createdByUserId,
      status: status,
      issueType: issueType,
      query: query,
    );
    final rows = _database.select(
      'SELECT COUNT(*) AS count FROM media_issues $where;',
      arguments,
    );
    return rows.first['count'] as int;
  }

  List<MediaIssueRecord> listIssues({
    required bool allowAdult,
    int? createdByUserId,
    IssueStatus? status,
    IssueType? issueType,
    String? query,
    int limit = 100,
    int offset = 0,
  }) {
    final (where, arguments) = _buildIssuesWhereClause(
      allowAdult: allowAdult,
      createdByUserId: createdByUserId,
      status: status,
      issueType: issueType,
      query: query,
    );
    arguments
      ..add(limit)
      ..add(offset);
    final rows = _database.select('''
      SELECT * FROM media_issues
      $where
      ORDER BY updated_at DESC, id DESC
      LIMIT ? OFFSET ?;
      ''', arguments);
    return rows.map(MediaIssueRecord.fromRow).toList(growable: false);
  }

  List<MediaIssueCommentRecord> listCommentsForIssue(int issueId) {
    final rows = _database.select(
      '''
      SELECT * FROM media_issue_comments
      WHERE issue_id = ?
      ORDER BY created_at ASC, id ASC;
      ''',
      <Object?>[issueId],
    );
    return rows.map(MediaIssueCommentRecord.fromRow).toList(growable: false);
  }

  Map<int, int> countCommentsByIssueIds(List<int> issueIds) {
    if (issueIds.isEmpty) {
      return const <int, int>{};
    }
    final placeholders = List<String>.filled(issueIds.length, '?').join(', ');
    final rows = _database.select('''
      SELECT issue_id, COUNT(*) AS count
      FROM media_issue_comments
      WHERE issue_id IN ($placeholders)
      GROUP BY issue_id;
      ''', issueIds);
    return <int, int>{
      for (final row in rows) row['issue_id'] as int: row['count'] as int,
    };
  }

  /// Appends a comment and updates `media_issues.updated_at` atomically.
  ({MediaIssueRecord issue, MediaIssueCommentRecord comment}) addComment({
    required int issueId,
    required int userId,
    required String message,
    DateTime? now,
  }) {
    final timestamp = sqliteUtcNow(now);
    return _manager.runInImmediateTransaction((database) {
      final existing = _selectIssueById(database, issueId);
      if (existing == null) {
        throw NotFoundError('Issue $issueId was not found.');
      }
      database.execute(
        '''
        INSERT INTO media_issue_comments (issue_id, user_id, message, created_at)
        VALUES (?, ?, ?, ?);
        ''',
        <Object?>[
          issueId,
          userId,
          requireNonEmptyText(message, 'message'),
          timestamp,
        ],
      );
      final commentId = database.lastInsertRowId;
      database.execute(
        '''
        UPDATE media_issues
        SET updated_at = ?
        WHERE id = ?;
        ''',
        <Object?>[timestamp, issueId],
      );
      return (
        issue: _selectIssueById(database, issueId)!,
        comment: _selectCommentById(database, commentId)!,
      );
    });
  }

  /// Transitions an issue between `open` and `resolved`, setting or clearing
  /// `resolved_by_user_id` and `resolved_at`.
  ({MediaIssueRecord issue, bool changed}) updateStatus({
    required int issueId,
    required IssueStatus status,
    required int actorUserId,
    DateTime? now,
  }) {
    final timestamp = sqliteUtcNow(now);
    return _manager.runInImmediateTransaction((database) {
      final existing = _selectIssueById(database, issueId);
      if (existing == null) {
        throw NotFoundError('Issue $issueId was not found.');
      }
      if (existing.status == status) {
        return (issue: existing, changed: false);
      }
      final int? resolvedBy = status == IssueStatus.resolved
          ? actorUserId
          : null;
      final String? resolvedAt = status == IssueStatus.resolved
          ? timestamp
          : null;
      database.execute(
        '''
        UPDATE media_issues
        SET status = ?,
            resolved_by_user_id = ?,
            resolved_at = ?,
            updated_at = ?
        WHERE id = ?;
        ''',
        <Object?>[status.wireValue, resolvedBy, resolvedAt, timestamp, issueId],
      );
      return (issue: _selectIssueById(database, issueId)!, changed: true);
    });
  }

  /// Deletes an issue by ID. Associated comments are removed by `ON DELETE CASCADE`.
  bool deleteIssue(int issueId) {
    _database.execute('DELETE FROM media_issues WHERE id = ?;', <Object?>[
      issueId,
    ]);
    return _database.updatedRows > 0;
  }

  /// Permanently marks an issue as adult (`is_adult = 1`).
  void ratchetIssueAdult(int issueId, {DateTime? now}) {
    _database.execute(
      '''
      UPDATE media_issues
      SET is_adult = 1, updated_at = ?
      WHERE id = ?;
      ''',
      <Object?>[sqliteUtcNow(now), issueId],
    );
  }

  /// Permanently marks all issues matching any ID in [mediaIds] as adult
  /// inside an existing transaction.
  static void ratchetMediaIdsInTransaction(
    Database database,
    Iterable<CanonicalMediaId> mediaIds,
    String timestamp,
  ) {
    for (final mediaId in mediaIds) {
      database.execute(
        '''
        UPDATE media_issues
        SET is_adult = 1, updated_at = ?
        WHERE media_type = ? AND provider_id = ? AND external_id = ?
          AND is_adult = 0;
        ''',
        <Object?>[
          timestamp,
          mediaId.mediaType.wireValue,
          mediaId.providerId,
          mediaId.externalId,
        ],
      );
    }
  }

  static MediaIssueRecord? _selectIssueById(Database database, int issueId) {
    final rows = database.select(
      'SELECT * FROM media_issues WHERE id = ? LIMIT 1;',
      <Object?>[issueId],
    );
    return rows.isEmpty ? null : MediaIssueRecord.fromRow(rows.first);
  }

  static MediaIssueCommentRecord? _selectCommentById(
    Database database,
    int commentId,
  ) {
    final rows = database.select(
      'SELECT * FROM media_issue_comments WHERE id = ? LIMIT 1;',
      <Object?>[commentId],
    );
    return rows.isEmpty ? null : MediaIssueCommentRecord.fromRow(rows.first);
  }
}
