import 'package:sqlite3/sqlite3.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'uniseerr_models.dart';
import 'watch_rule_repository.dart';

/// SQLite repository for UniSeerr user accounts.
final class UserRepository {
  UserRepository(this._manager);

  final SqliteDatabaseManager _manager;

  Database get _database => _manager.database;

  int countUsers() {
    final rows = _database.select('SELECT COUNT(*) AS count FROM users;');
    return rows.first['count'] as int;
  }

  /// Atomically creates the initial administrator account only when the `users`
  /// table is empty, preventing race conditions during first-run setup.
  UserRecord createInitialAdmin({
    required String username,
    required String displayName,
    String? email,
    String? passwordHash,
    bool allowAdult = false,
    String? oidcIssuer,
    String? oidcSubject,
    DateTime? now,
  }) {
    final cleanUsername = _requireText(username, 'username');
    final cleanDisplayName = _requireText(displayName, 'displayName');
    final timestamp = _isoNow(now);
    return _manager.runInImmediateTransaction((database) {
      final existing = database.select('SELECT COUNT(*) AS count FROM users;');
      if ((existing.first['count'] as int) > 0) {
        throw const ConflictError(
          'Initial administrator account has already been created.',
          code: 'setup_already_completed',
        );
      }
      database.execute(
        '''
        INSERT INTO users (
          username, display_name, email, password_hash, role, allow_adult,
          oidc_issuer, oidc_subject, auto_approve, quota_limit,
          quota_window_days, is_active, created_at, updated_at
        ) VALUES (?, ?, ?, ?, 'admin', ?, ?, ?, 1, NULL, 7, 1, ?, ?);
        ''',
        <Object?>[
          cleanUsername,
          cleanDisplayName,
          _normalizeOptional(email),
          passwordHash,
          allowAdult ? 1 : 0,
          _normalizeOptional(oidcIssuer),
          _normalizeOptional(oidcSubject),
          timestamp,
          timestamp,
        ],
      );
      return _selectById(database, database.lastInsertRowId)!;
    });
  }

  /// Creates a user record, mapping uniqueness violations to [ConflictError].
  UserRecord createUser({
    required String username,
    required String displayName,
    String? email,
    String? passwordHash,
    UserRole role = UserRole.user,
    bool allowAdult = false,
    String? oidcIssuer,
    String? oidcSubject,
    bool autoApprove = false,
    int? quotaLimit,
    int quotaWindowDays = 7,
    bool isActive = true,
    DateTime? now,
  }) {
    final cleanUsername = _requireText(username, 'username');
    final cleanDisplayName = _requireText(displayName, 'displayName');
    if (quotaLimit != null && quotaLimit < 0) {
      throw const ValidationError('quotaLimit must be non-negative.');
    }
    if (quotaWindowDays < 1) {
      throw const ValidationError('quotaWindowDays must be at least 1.');
    }
    final timestamp = _isoNow(now);
    try {
      _database.execute(
        '''
        INSERT INTO users (
          username, display_name, email, password_hash, role, allow_adult,
          oidc_issuer, oidc_subject, auto_approve, quota_limit,
          quota_window_days, is_active, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        ''',
        <Object?>[
          cleanUsername,
          cleanDisplayName,
          _normalizeOptional(email),
          passwordHash,
          role.wireValue,
          allowAdult ? 1 : 0,
          _normalizeOptional(oidcIssuer),
          _normalizeOptional(oidcSubject),
          autoApprove ? 1 : 0,
          quotaLimit,
          quotaWindowDays,
          isActive ? 1 : 0,
          timestamp,
          timestamp,
        ],
      );
    } on SqliteException catch (error) {
      if (error.extendedResultCode == 2067 || error.resultCode == 19) {
        throw const ConflictError(
          'A user with that username or OIDC identity already exists.',
        );
      }
      rethrow;
    }
    return getUserById(_database.lastInsertRowId)!;
  }

  UserRecord? getUserById(int userId) => _selectById(_database, userId);

  UserRecord? getUserByUsername(String username) {
    final rows = _database.select(
      'SELECT * FROM users WHERE username = ? LIMIT 1;',
      <Object?>[username.trim()],
    );
    return rows.isEmpty ? null : UserRecord.fromRow(rows.first);
  }

  UserRecord? getUserByOidcIdentity({
    required String issuer,
    required String subject,
  }) {
    final rows = _database.select(
      'SELECT * FROM users WHERE oidc_issuer = ? AND oidc_subject = ? LIMIT 1;',
      <Object?>[issuer.trim(), subject.trim()],
    );
    return rows.isEmpty ? null : UserRecord.fromRow(rows.first);
  }

  List<UserRecord> listUsers() {
    final rows = _database.select('SELECT * FROM users ORDER BY id ASC;');
    return rows.map(UserRecord.fromRow).toList(growable: false);
  }

  /// Updates mutable user attributes. Automatically pauses adult watch rules
  /// if [allowAdult] transitions from `true` to `false`.
  UserRecord updateUser(
    int userId, {
    String? displayName,
    String? email,
    bool clearEmail = false,
    String? passwordHash,
    UserRole? role,
    bool? allowAdult,
    bool? autoApprove,
    int? quotaLimit,
    bool clearQuotaLimit = false,
    int? quotaWindowDays,
    bool? isActive,
    DateTime? now,
  }) {
    if (quotaLimit != null && quotaLimit < 0) {
      throw const ValidationError('quotaLimit must be non-negative.');
    }
    if (quotaWindowDays != null && quotaWindowDays < 1) {
      throw const ValidationError('quotaWindowDays must be at least 1.');
    }
    final timestamp = _isoNow(now);
    return _manager.runInImmediateTransaction((database) {
      final existing = _selectById(database, userId);
      if (existing == null) {
        throw NotFoundError('User $userId was not found.');
      }
      final nextAllowAdult = allowAdult ?? existing.allowAdult;
      database.execute(
        '''
        UPDATE users SET
          display_name = ?,
          email = ?,
          password_hash = ?,
          role = ?,
          allow_adult = ?,
          auto_approve = ?,
          quota_limit = ?,
          quota_window_days = ?,
          is_active = ?,
          updated_at = ?
        WHERE id = ?;
        ''',
        <Object?>[
          displayName != null
              ? _requireText(displayName, 'displayName')
              : existing.displayName,
          clearEmail ? null : (_normalizeOptional(email) ?? existing.email),
          passwordHash ?? existing.passwordHash,
          (role ?? existing.role).wireValue,
          nextAllowAdult ? 1 : 0,
          (autoApprove ?? existing.autoApprove) ? 1 : 0,
          clearQuotaLimit ? null : (quotaLimit ?? existing.quotaLimit),
          quotaWindowDays ?? existing.quotaWindowDays,
          (isActive ?? existing.isActive) ? 1 : 0,
          timestamp,
          userId,
        ],
      );
      if (existing.allowAdult && !nextAllowAdult) {
        WatchRuleRepository.pauseAdultRulesInTransaction(
          database,
          userId,
          timestamp,
        );
      }
      return _selectById(database, userId)!;
    });
  }

  static UserRecord? _selectById(Database database, int userId) {
    final rows = database.select(
      'SELECT * FROM users WHERE id = ? LIMIT 1;',
      <Object?>[userId],
    );
    return rows.isEmpty ? null : UserRecord.fromRow(rows.first);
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

  static String? _normalizeOptional(String? value) {
    if (value == null) {
      return null;
    }
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
}
