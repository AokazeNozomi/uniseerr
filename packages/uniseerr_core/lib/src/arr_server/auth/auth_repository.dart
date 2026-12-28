import 'package:meta/meta.dart';

import '../../errors/domain_errors.dart';
import '../../storage/sqlite_helpers.dart';

String _utcNowIso() => formatSqliteUtcTimestamp(DateTime.now());

/// Single persisted local administrator account record.
@immutable
final class AdminAccount {
  const AdminAccount({
    required this.username,
    required this.passwordHash,
    required this.createdAt,
    required this.updatedAt,
  });

  final String username;
  final String passwordHash;
  final String createdAt;
  final String updatedAt;
}

/// Persisted hashed browser session record.
@immutable
final class AdminSession {
  const AdminSession({
    required this.tokenHash,
    required this.username,
    required this.expiresAt,
    required this.createdAt,
  });

  final String tokenHash;
  final String username;
  final DateTime expiresAt;
  final String createdAt;
}

/// Repository for `admin_account` and `admin_sessions`.
final class AuthRepository {
  const AuthRepository(this._manager);

  final SqliteDatabaseManager _manager;

  AdminAccount? getAdminAccount() {
    final rows = _manager.database.select(
      'SELECT username, password_hash, created_at, updated_at '
      'FROM admin_account WHERE id = 1 LIMIT 1;',
    );
    if (rows.isEmpty) {
      return null;
    }
    final row = rows.first;
    return AdminAccount(
      username: row['username'] as String,
      passwordHash: row['password_hash'] as String,
      createdAt: row['created_at'] as String,
      updatedAt: row['updated_at'] as String,
    );
  }

  void createAdminAccount({
    required String username,
    required String passwordHash,
  }) {
    final now = _utcNowIso();
    _manager.runInImmediateTransaction((database) {
      final existing = database.select(
        'SELECT 1 FROM admin_account WHERE id = 1 LIMIT 1;',
      );
      if (existing.isNotEmpty) {
        throw const ConflictError('Admin account has already been configured.');
      }
      database.execute(
        'INSERT INTO admin_account (id, username, password_hash, created_at, updated_at) '
        'VALUES (1, ?, ?, ?, ?);',
        <Object?>[username, passwordHash, now, now],
      );
    });
  }

  void createSession({
    required String tokenHash,
    required String username,
    required DateTime expiresAt,
  }) {
    _manager.database.execute(
      'INSERT INTO admin_sessions (token_hash, username, expires_at, created_at) '
      'VALUES (?, ?, ?, ?);',
      <Object?>[
        tokenHash,
        username,
        formatSqliteUtcTimestamp(expiresAt),
        _utcNowIso(),
      ],
    );
  }

  AdminSession? findActiveSession(String tokenHash, {DateTime? now}) {
    final reference = (now ?? DateTime.now()).toUtc();
    final rows = _manager.database.select(
      'SELECT token_hash, username, expires_at, created_at '
      'FROM admin_sessions WHERE token_hash = ? LIMIT 1;',
      <Object?>[tokenHash],
    );
    if (rows.isEmpty) {
      return null;
    }
    final row = rows.first;
    final expiresAt = DateTime.parse(row['expires_at'] as String).toUtc();
    if (!expiresAt.isAfter(reference)) {
      deleteSession(tokenHash);
      return null;
    }
    return AdminSession(
      tokenHash: row['token_hash'] as String,
      username: row['username'] as String,
      expiresAt: expiresAt,
      createdAt: row['created_at'] as String,
    );
  }

  void deleteSession(String tokenHash) {
    _manager.database.execute(
      'DELETE FROM admin_sessions WHERE token_hash = ?;',
      <Object?>[tokenHash],
    );
  }

  int pruneExpiredSessions({DateTime? now}) {
    final reference = formatSqliteUtcTimestamp(now ?? DateTime.now());
    _manager.database.execute(
      'DELETE FROM admin_sessions WHERE julianday(expires_at) <= julianday(?);',
      <Object?>[reference],
    );
    return _manager.database.updatedRows;
  }
}
