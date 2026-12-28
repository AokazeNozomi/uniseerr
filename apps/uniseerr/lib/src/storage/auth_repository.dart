import 'package:sqlite3/sqlite3.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'uniseerr_models.dart';

/// SQLite repository for browser sessions, personal API keys, and ephemeral
/// OIDC authorization states.
final class AuthRepository {
  AuthRepository(this._manager);

  /// Maximum number of concurrent ephemeral OIDC flow states retained.
  static const int maxOidcAuthStates = 1000;

  /// Minimum interval between `api_keys.last_used_at` updates.
  static const Duration apiKeyLastUsedThrottle = Duration(seconds: 60);

  final SqliteDatabaseManager _manager;

  Database get _database => _manager.database;

  // ---------------------------------------------------------------------------
  // Sessions
  // ---------------------------------------------------------------------------

  SessionRecord createSession({
    required String tokenHash,
    required int userId,
    required DateTime expiresAt,
    DateTime? now,
  }) {
    final createdAt = (now ?? DateTime.now()).toUtc();
    _database.execute(
      '''
      INSERT INTO sessions (token_hash, user_id, expires_at, created_at)
      VALUES (?, ?, ?, ?);
      ''',
      <Object?>[
        requireNonEmptyText(tokenHash, 'tokenHash'),
        userId,
        formatSqliteUtcTimestamp(expiresAt),
        formatSqliteUtcTimestamp(createdAt),
      ],
    );
    return SessionRecord(
      tokenHash: tokenHash,
      userId: userId,
      expiresAt: expiresAt.toUtc(),
      createdAt: createdAt,
    );
  }

  SessionRecord? getSession(String tokenHash, {DateTime? now}) {
    final rows = _database.select(
      'SELECT * FROM sessions WHERE token_hash = ? LIMIT 1;',
      <Object?>[tokenHash],
    );
    if (rows.isEmpty) {
      return null;
    }
    final record = SessionRecord.fromRow(rows.first);
    if (record.isExpired(now)) {
      deleteSession(tokenHash);
      return null;
    }
    return record;
  }

  void deleteSession(String tokenHash) {
    _database.execute('DELETE FROM sessions WHERE token_hash = ?;', <Object?>[
      tokenHash,
    ]);
  }

  void deleteSessionsForUser(int userId) {
    _database.execute('DELETE FROM sessions WHERE user_id = ?;', <Object?>[
      userId,
    ]);
  }

  int deleteExpiredSessions({DateTime? now}) {
    _database.execute('DELETE FROM sessions WHERE expires_at <= ?;', <Object?>[
      sqliteUtcNow(now),
    ]);
    return _database.updatedRows;
  }

  // ---------------------------------------------------------------------------
  // API Keys
  // ---------------------------------------------------------------------------

  ApiKeyRecord createApiKey({
    required int userId,
    required String name,
    required String keyPrefix,
    required String keyHash,
    DateTime? now,
  }) {
    final createdAt = (now ?? DateTime.now()).toUtc();
    try {
      _database.execute(
        '''
        INSERT INTO api_keys (user_id, name, key_prefix, key_hash, last_used_at, created_at)
        VALUES (?, ?, ?, ?, NULL, ?);
        ''',
        <Object?>[
          userId,
          requireNonEmptyText(name, 'name'),
          requireNonEmptyText(keyPrefix, 'keyPrefix'),
          requireNonEmptyText(keyHash, 'keyHash'),
          formatSqliteUtcTimestamp(createdAt),
        ],
      );
    } on SqliteException catch (error) {
      if (error.extendedResultCode == 2067 || error.resultCode == 19) {
        throw const ConflictError('API key hash collision.');
      }
      rethrow;
    }
    return ApiKeyRecord(
      id: _database.lastInsertRowId,
      userId: userId,
      name: name.trim(),
      keyPrefix: keyPrefix.trim(),
      keyHash: keyHash.trim(),
      createdAt: createdAt,
    );
  }

  ApiKeyRecord? getApiKeyByHash(String keyHash) {
    final rows = _database.select(
      'SELECT * FROM api_keys WHERE key_hash = ? LIMIT 1;',
      <Object?>[keyHash],
    );
    return rows.isEmpty ? null : ApiKeyRecord.fromRow(rows.first);
  }

  List<ApiKeyRecord> listApiKeysForUser(int userId) {
    final rows = _database.select(
      'SELECT * FROM api_keys WHERE user_id = ? ORDER BY id ASC;',
      <Object?>[userId],
    );
    return rows.map(ApiKeyRecord.fromRow).toList(growable: false);
  }

  /// Records API key usage only when never recorded or at least
  /// [apiKeyLastUsedThrottle] has elapsed to avoid write amplification.
  void touchApiKeyLastUsed(int apiKeyId, {DateTime? now}) {
    final reference = (now ?? DateTime.now()).toUtc();
    final timestamp = formatSqliteUtcTimestamp(reference);
    final staleCutoff = formatSqliteUtcTimestamp(
      reference.subtract(apiKeyLastUsedThrottle),
    );
    _database.execute(
      '''
      UPDATE api_keys
      SET last_used_at = ?
      WHERE id = ? AND (last_used_at IS NULL OR last_used_at <= ?);
      ''',
      <Object?>[timestamp, apiKeyId, staleCutoff],
    );
  }

  bool deleteApiKey(int apiKeyId, {int? userId}) {
    if (userId != null) {
      _database.execute(
        'DELETE FROM api_keys WHERE id = ? AND user_id = ?;',
        <Object?>[apiKeyId, userId],
      );
    } else {
      _database.execute('DELETE FROM api_keys WHERE id = ?;', <Object?>[
        apiKeyId,
      ]);
    }
    return _database.updatedRows > 0;
  }

  // ---------------------------------------------------------------------------
  // OIDC Auth States (capped at 1,000 rows)
  // ---------------------------------------------------------------------------

  /// Stores an ephemeral OIDC flow state while pruning expired rows and
  /// enforcing the [maxOidcAuthStates] ceiling by evicting the oldest entries.
  OidcAuthStateRecord insertOidcAuthState({
    required String stateHash,
    required String nonce,
    required String codeVerifier,
    required String browserBindingHash,
    required String redirectPath,
    required DateTime expiresAt,
    DateTime? now,
  }) {
    final createdAt = (now ?? DateTime.now()).toUtc();
    final nowIso = formatSqliteUtcTimestamp(createdAt);
    return _manager.runInImmediateTransaction((database) {
      database.execute(
        'DELETE FROM oidc_auth_states WHERE expires_at <= ?;',
        <Object?>[nowIso],
      );
      database.execute(
        '''
        INSERT INTO oidc_auth_states (
          state_hash, nonce, code_verifier, browser_binding_hash,
          redirect_path, expires_at, created_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?);
        ''',
        <Object?>[
          requireNonEmptyText(stateHash, 'stateHash'),
          requireNonEmptyText(nonce, 'nonce'),
          requireNonEmptyText(codeVerifier, 'codeVerifier'),
          requireNonEmptyText(browserBindingHash, 'browserBindingHash'),
          requireNonEmptyText(redirectPath, 'redirectPath'),
          formatSqliteUtcTimestamp(expiresAt),
          nowIso,
        ],
      );
      final countRow = database.select(
        'SELECT COUNT(*) AS count FROM oidc_auth_states;',
      );
      final count = countRow.first['count'] as int;
      final overflow = count - maxOidcAuthStates;
      if (overflow > 0) {
        database.execute(
          '''
          DELETE FROM oidc_auth_states
          WHERE state_hash IN (
            SELECT state_hash FROM oidc_auth_states
            ORDER BY created_at ASC, rowid ASC
            LIMIT ?
          );
          ''',
          <Object?>[overflow],
        );
      }
      return OidcAuthStateRecord(
        stateHash: stateHash.trim(),
        nonce: nonce.trim(),
        codeVerifier: codeVerifier.trim(),
        browserBindingHash: browserBindingHash.trim(),
        redirectPath: redirectPath.trim(),
        expiresAt: expiresAt.toUtc(),
        createdAt: createdAt,
      );
    });
  }

  /// Atomically consumes and removes an OIDC flow state, returning `null` if
  /// missing or expired.
  OidcAuthStateRecord? consumeOidcAuthState(String stateHash, {DateTime? now}) {
    final reference = (now ?? DateTime.now()).toUtc();
    return _manager.runInImmediateTransaction((database) {
      final rows = database.select(
        'SELECT * FROM oidc_auth_states WHERE state_hash = ? LIMIT 1;',
        <Object?>[stateHash],
      );
      if (rows.isEmpty) {
        return null;
      }
      database.execute(
        'DELETE FROM oidc_auth_states WHERE state_hash = ?;',
        <Object?>[stateHash],
      );
      final record = OidcAuthStateRecord.fromRow(rows.first);
      return record.isExpired(reference) ? null : record;
    });
  }

  /// Returns the current number of stored OIDC auth states.
  int countOidcAuthStates() {
    final rows = _database.select(
      'SELECT COUNT(*) AS count FROM oidc_auth_states;',
    );
    return rows.first['count'] as int;
  }
}
