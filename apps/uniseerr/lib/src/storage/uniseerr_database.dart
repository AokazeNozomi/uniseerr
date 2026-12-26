import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/media_identity.dart';
import 'uniseerr_models.dart';

/// SQLite WAL database and repository layer for UniSeerr.
class UniseerrDatabase {
  UniseerrDatabase._(this.manager);

  /// Maximum number of concurrent ephemeral OIDC flow states retained.
  static const int maxOidcAuthStates = 1000;

  final SqliteDatabaseManager manager;

  Database get _database => manager.database;

  static final List<DatabaseMigration> _migrations = <DatabaseMigration>[
    DatabaseMigration(
      version: 1,
      description: 'Create UniSeerr v1 schema',
      up: _createSchemaV1,
    ),
  ];

  /// Opens or creates the SQLite database at [filePath] and runs migrations.
  factory UniseerrDatabase.open(
    String filePath, {
    int busyTimeoutMilliseconds = 5000,
  }) {
    final manager = SqliteDatabaseManager.open(
      filePath,
      busyTimeoutMilliseconds: busyTimeoutMilliseconds,
    );
    try {
      manager.migrate(_migrations);
    } catch (_) {
      manager.close();
      rethrow;
    }
    return UniseerrDatabase._(manager);
  }

  /// Opens an isolated in-memory database with v1 schema applied.
  factory UniseerrDatabase.inMemory({int busyTimeoutMilliseconds = 5000}) {
    return UniseerrDatabase.open(
      ':memory:',
      busyTimeoutMilliseconds: busyTimeoutMilliseconds,
    );
  }

  static void _createSchemaV1(Database database) {
    database
      ..execute('''
        CREATE TABLE users (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          username TEXT NOT NULL UNIQUE COLLATE NOCASE,
          display_name TEXT NOT NULL,
          email TEXT,
          password_hash TEXT,
          role TEXT NOT NULL CHECK (role IN ('admin', 'user')),
          allow_adult INTEGER NOT NULL DEFAULT 0 CHECK (allow_adult IN (0, 1)),
          oidc_issuer TEXT,
          oidc_subject TEXT,
          auto_approve INTEGER NOT NULL DEFAULT 0 CHECK (auto_approve IN (0, 1)),
          quota_limit INTEGER,
          quota_window_days INTEGER NOT NULL DEFAULT 7,
          is_active INTEGER NOT NULL DEFAULT 1 CHECK (is_active IN (0, 1)),
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          UNIQUE (oidc_issuer, oidc_subject)
        );
      ''')
      ..execute('''
        CREATE TABLE sessions (
          token_hash TEXT PRIMARY KEY,
          user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
          expires_at TEXT NOT NULL,
          created_at TEXT NOT NULL
        );
      ''')
      ..execute('CREATE INDEX idx_sessions_user_id ON sessions(user_id);')
      ..execute('CREATE INDEX idx_sessions_expires_at ON sessions(expires_at);')
      ..execute('''
        CREATE TABLE api_keys (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
          name TEXT NOT NULL,
          key_prefix TEXT NOT NULL,
          key_hash TEXT NOT NULL UNIQUE,
          last_used_at TEXT,
          created_at TEXT NOT NULL
        );
      ''')
      ..execute('CREATE INDEX idx_api_keys_user_id ON api_keys(user_id);')
      ..execute('''
        CREATE TABLE oidc_auth_states (
          state_hash TEXT PRIMARY KEY,
          nonce TEXT NOT NULL,
          code_verifier TEXT NOT NULL,
          browser_binding_hash TEXT NOT NULL,
          redirect_path TEXT NOT NULL,
          expires_at TEXT NOT NULL,
          created_at TEXT NOT NULL
        );
      ''')
      ..execute(
        'CREATE INDEX idx_oidc_states_expires_at ON oidc_auth_states(expires_at);',
      )
      ..execute(
        'CREATE INDEX idx_oidc_states_created_at ON oidc_auth_states(created_at);',
      )
      ..execute('''
        CREATE TABLE app_settings (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL,
          updated_at TEXT NOT NULL
        );
      ''')
      ..execute('''
        CREATE TABLE service_instances (
          id TEXT PRIMARY KEY,
          kind TEXT NOT NULL CHECK (kind IN (
            'radarr', 'sonarr', 'whisparr', 'scryer',
            'inkarr', 'phonarr', 'jellyfin', 'komga', 'shoko'
          )),
          name TEXT NOT NULL,
          base_url TEXT NOT NULL,
          public_url TEXT,
          api_key TEXT,
          webhook_secret TEXT,
          media_types_json TEXT NOT NULL,
          is_adult INTEGER NOT NULL DEFAULT 0 CHECK (is_adult IN (0, 1)),
          enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
          default_root_folder TEXT,
          default_quality_profile_id INTEGER,
          extra_json TEXT NOT NULL,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL
        );
      ''')
      ..execute('''
        CREATE TABLE library_items (
          media_type TEXT NOT NULL,
          provider_id TEXT NOT NULL,
          external_id TEXT NOT NULL,
          canonical_ids_json TEXT NOT NULL,
          title TEXT NOT NULL,
          subtitle TEXT,
          is_adult INTEGER NOT NULL DEFAULT 0 CHECK (is_adult IN (0, 1)),
          instance_id TEXT REFERENCES service_instances(id) ON DELETE SET NULL,
          playback_url TEXT,
          cover_ref TEXT,
          capabilities_state_json TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          PRIMARY KEY (media_type, provider_id, external_id)
        );
      ''')
      ..execute(
        'CREATE INDEX idx_library_items_instance ON library_items(instance_id);',
      )
      ..execute(
        'CREATE INDEX idx_library_items_adult_updated ON library_items(is_adult, updated_at);',
      )
      ..execute('''
        CREATE TABLE media_requests (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          media_type TEXT NOT NULL,
          provider_id TEXT NOT NULL,
          external_id TEXT NOT NULL,
          title TEXT NOT NULL,
          is_adult INTEGER NOT NULL DEFAULT 0 CHECK (is_adult IN (0, 1)),
          requested_by_user_id INTEGER REFERENCES users(id) ON DELETE SET NULL,
          status TEXT NOT NULL,
          fulfillment_instance_id TEXT REFERENCES service_instances(id) ON DELETE SET NULL,
          remote_request_id TEXT,
          progress_percent REAL NOT NULL DEFAULT 0,
          stage TEXT NOT NULL DEFAULT 'queued',
          message TEXT,
          error TEXT,
          release_override_json TEXT,
          options_json TEXT NOT NULL,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL
        );
      ''')
      ..execute(
        'CREATE INDEX idx_media_requests_identity ON media_requests(media_type, provider_id, external_id);',
      )
      ..execute(
        'CREATE INDEX idx_media_requests_user ON media_requests(requested_by_user_id, created_at);',
      )
      ..execute(
        'CREATE INDEX idx_media_requests_fulfillment ON media_requests(fulfillment_instance_id, remote_request_id);',
      )
      ..execute('''
        CREATE TABLE quota_usage_events (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
          media_type TEXT NOT NULL,
          request_id INTEGER REFERENCES media_requests(id) ON DELETE SET NULL,
          created_at TEXT NOT NULL
        );
      ''')
      ..execute(
        'CREATE INDEX idx_quota_events_user_created ON quota_usage_events(user_id, created_at);',
      )
      ..execute('''
        CREATE TABLE watch_rules (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
          name TEXT NOT NULL,
          media_type TEXT NOT NULL,
          provider_id TEXT NOT NULL,
          query TEXT NOT NULL,
          max_pages INTEGER NOT NULL DEFAULT 3,
          is_adult INTEGER NOT NULL DEFAULT 0 CHECK (is_adult IN (0, 1)),
          enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
          auto_paused INTEGER NOT NULL DEFAULT 0 CHECK (auto_paused IN (0, 1)),
          last_checked_at TEXT,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL
        );
      ''')
      ..execute('CREATE INDEX idx_watch_rules_user ON watch_rules(user_id);')
      ..execute(
        'CREATE INDEX idx_watch_rules_enabled_adult ON watch_rules(enabled, is_adult);',
      );
  }

  /// Closes the underlying SQLite connection.
  void close() => manager.close();

  static String _isoNow([DateTime? timestamp]) =>
      (timestamp ?? DateTime.now()).toUtc().toIso8601String();

  // ---------------------------------------------------------------------------
  // Users
  // ---------------------------------------------------------------------------

  /// Returns the total number of user records.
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
    return manager.runInImmediateTransaction((database) {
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
      final userId = database.lastInsertRowId;
      return _selectUserById(database, userId)!;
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

  UserRecord? getUserById(int userId) => _selectUserById(_database, userId);

  UserRecord? _selectUserById(Database database, int userId) {
    final rows = database.select(
      'SELECT * FROM users WHERE id = ? LIMIT 1;',
      <Object?>[userId],
    );
    return rows.isEmpty ? null : UserRecord.fromRow(rows.first);
  }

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
    return manager.runInImmediateTransaction((database) {
      final existing = _selectUserById(database, userId);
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
        _pauseAdultRulesForUser(database, userId, timestamp);
      }
      return _selectUserById(database, userId)!;
    });
  }

  /// Deletes a user record by ID. Returns `true` if a row was removed.
  bool deleteUser(int userId) {
    _database.execute('DELETE FROM users WHERE id = ?;', <Object?>[userId]);
    return _database.updatedRows > 0;
  }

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
        _requireText(tokenHash, 'tokenHash'),
        userId,
        expiresAt.toUtc().toIso8601String(),
        createdAt.toIso8601String(),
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
    _database.execute(
      'DELETE FROM sessions WHERE julianday(expires_at) <= julianday(?);',
      <Object?>[_isoNow(now)],
    );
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
          _requireText(name, 'name'),
          _requireText(keyPrefix, 'keyPrefix'),
          _requireText(keyHash, 'keyHash'),
          createdAt.toIso8601String(),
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

  void touchApiKeyLastUsed(int apiKeyId, {DateTime? now}) {
    _database.execute(
      'UPDATE api_keys SET last_used_at = ? WHERE id = ?;',
      <Object?>[_isoNow(now), apiKeyId],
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
    final nowIso = createdAt.toIso8601String();
    return manager.runInImmediateTransaction((database) {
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
          _requireText(stateHash, 'stateHash'),
          _requireText(nonce, 'nonce'),
          _requireText(codeVerifier, 'codeVerifier'),
          _requireText(browserBindingHash, 'browserBindingHash'),
          _requireText(redirectPath, 'redirectPath'),
          expiresAt.toUtc().toIso8601String(),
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
    return manager.runInImmediateTransaction((database) {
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

  // ---------------------------------------------------------------------------
  // Application Settings
  // ---------------------------------------------------------------------------

  String? getSetting(String key) {
    final rows = _database.select(
      'SELECT value FROM app_settings WHERE key = ? LIMIT 1;',
      <Object?>[key],
    );
    return rows.isEmpty ? null : rows.first['value'] as String;
  }

  Map<String, String> listSettings() {
    final rows = _database.select(
      'SELECT key, value FROM app_settings ORDER BY key ASC;',
    );
    return <String, String>{
      for (final row in rows) row['key'] as String: row['value'] as String,
    };
  }

  void setSetting(String key, String value, {DateTime? now}) {
    _database.execute(
      '''
      INSERT INTO app_settings (key, value, updated_at)
      VALUES (?, ?, ?)
      ON CONFLICT(key) DO UPDATE SET
        value = excluded.value,
        updated_at = excluded.updated_at;
      ''',
      <Object?>[_requireText(key, 'key'), value, _isoNow(now)],
    );
  }

  void deleteSetting(String key) {
    _database.execute('DELETE FROM app_settings WHERE key = ?;', <Object?>[
      key,
    ]);
  }

  // ---------------------------------------------------------------------------
  // Service Instances (with Origin-Change Secret Guard)
  // ---------------------------------------------------------------------------

  ServiceInstanceRecord createInstance({
    required String id,
    required ServiceInstanceKind kind,
    required String name,
    required String baseUrl,
    String? publicUrl,
    String? apiKey,
    String? webhookSecret,
    List<MediaType> mediaTypes = const <MediaType>[],
    bool isAdult = false,
    bool enabled = true,
    String? defaultRootFolder,
    int? defaultQualityProfileId,
    Map<String, Object?> extra = const <String, Object?>{},
    DateTime? now,
  }) {
    final cleanId = _requireText(id, 'id');
    final cleanName = _requireText(name, 'name');
    final cleanBaseUrl = _requireText(baseUrl, 'baseUrl');
    if (normalizeOrigin(cleanBaseUrl) == null) {
      throw const ValidationError('Invalid service instance base URL.');
    }
    final cleanPublicUrl = _normalizeOptional(publicUrl);
    if (cleanPublicUrl != null && normalizeOrigin(cleanPublicUrl) == null) {
      throw const ValidationError('Invalid service instance public URL.');
    }
    final timestamp = _isoNow(now);
    try {
      _database.execute(
        '''
        INSERT INTO service_instances (
          id, kind, name, base_url, public_url, api_key, webhook_secret,
          media_types_json, is_adult, enabled, default_root_folder,
          default_quality_profile_id, extra_json, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        ''',
        <Object?>[
          cleanId,
          kind.wireValue,
          cleanName,
          cleanBaseUrl,
          cleanPublicUrl,
          _normalizeOptional(apiKey),
          _normalizeOptional(webhookSecret),
          jsonEncode(mediaTypes.map((type) => type.wireValue).toList()),
          isAdult ? 1 : 0,
          enabled ? 1 : 0,
          _normalizeOptional(defaultRootFolder),
          defaultQualityProfileId,
          jsonEncode(extra),
          timestamp,
          timestamp,
        ],
      );
    } on SqliteException catch (error) {
      if (error.extendedResultCode == 2067 || error.resultCode == 19) {
        throw ConflictError('Service instance "$cleanId" already exists.');
      }
      rethrow;
    }
    return getInstanceById(cleanId)!;
  }

  ServiceInstanceRecord? getInstanceById(String id) =>
      _selectInstanceById(_database, id);

  ServiceInstanceRecord? _selectInstanceById(Database database, String id) {
    final rows = database.select(
      'SELECT * FROM service_instances WHERE id = ? LIMIT 1;',
      <Object?>[id],
    );
    return rows.isEmpty ? null : ServiceInstanceRecord.fromRow(rows.first);
  }

  List<ServiceInstanceRecord> listInstances({
    ServiceInstanceKind? kind,
    bool? enabled,
  }) {
    final clauses = <String>[];
    final arguments = <Object?>[];
    if (kind != null) {
      clauses.add('kind = ?');
      arguments.add(kind.wireValue);
    }
    if (enabled != null) {
      clauses.add('enabled = ?');
      arguments.add(enabled ? 1 : 0);
    }
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
    final rows = _database.select(
      'SELECT * FROM service_instances $where ORDER BY name ASC, id ASC;',
      arguments,
    );
    return rows.map(ServiceInstanceRecord.fromRow).toList(growable: false);
  }

  /// Updates a service instance while enforcing the origin-change secret guard:
  /// changing `baseUrl` to a different origin fails unless existing secrets
  /// (`apiKey` and `webhookSecret`) are each explicitly re-supplied or cleared.
  ServiceInstanceRecord updateInstance(
    String id, {
    String? name,
    String? baseUrl,
    String? publicUrl,
    bool clearPublicUrl = false,
    String? apiKey,
    bool clearApiKey = false,
    String? webhookSecret,
    bool clearWebhookSecret = false,
    List<MediaType>? mediaTypes,
    bool? isAdult,
    bool? enabled,
    String? defaultRootFolder,
    bool clearDefaultRootFolder = false,
    int? defaultQualityProfileId,
    bool clearDefaultQualityProfileId = false,
    Map<String, Object?>? extra,
    DateTime? now,
  }) {
    if (clearApiKey && apiKey != null && apiKey.trim().isNotEmpty) {
      throw const ValidationError(
        'Cannot simultaneously supply and clear apiKey.',
      );
    }
    if (clearWebhookSecret &&
        webhookSecret != null &&
        webhookSecret.trim().isNotEmpty) {
      throw const ValidationError(
        'Cannot simultaneously supply and clear webhookSecret.',
      );
    }
    if (apiKey != null && apiKey.trim().isEmpty) {
      throw const ValidationError(
        'Supply a non-empty apiKey or pass clearApiKey: true.',
      );
    }
    if (webhookSecret != null && webhookSecret.trim().isEmpty) {
      throw const ValidationError(
        'Supply a non-empty webhookSecret or pass clearWebhookSecret: true.',
      );
    }

    final timestamp = _isoNow(now);
    return manager.runInImmediateTransaction((database) {
      final existing = _selectInstanceById(database, id);
      if (existing == null) {
        throw NotFoundError('Service instance "$id" was not found.');
      }

      final nextBaseUrl = baseUrl != null
          ? _requireText(baseUrl, 'baseUrl')
          : existing.baseUrl;
      final nextOrigin = normalizeOrigin(nextBaseUrl);
      if (nextOrigin == null) {
        throw const ValidationError('Invalid service instance base URL.');
      }
      final existingOrigin = normalizeOrigin(existing.baseUrl);
      final originChanged =
          existingOrigin == null || nextOrigin != existingOrigin;

      if (originChanged) {
        final hasApiKey =
            existing.apiKey != null && existing.apiKey!.isNotEmpty;
        final hasWebhookSecret =
            existing.webhookSecret != null &&
            existing.webhookSecret!.isNotEmpty;
        final apiKeyHandled = !hasApiKey || clearApiKey || apiKey != null;
        final webhookSecretHandled =
            !hasWebhookSecret || clearWebhookSecret || webhookSecret != null;
        if (!apiKeyHandled || !webhookSecretHandled) {
          throw const ValidationError(
            'Changing base_url to a different origin requires explicitly '
            're-supplying or clearing api_key and webhook_secret.',
            code: 'origin_change_requires_secret_confirmation',
          );
        }
      }

      final nextPublicUrl = clearPublicUrl
          ? null
          : (_normalizeOptional(publicUrl) ?? existing.publicUrl);
      if (nextPublicUrl != null && normalizeOrigin(nextPublicUrl) == null) {
        throw const ValidationError('Invalid service instance public URL.');
      }

      final nextApiKey = clearApiKey
          ? null
          : (_normalizeOptional(apiKey) ?? existing.apiKey);
      final nextWebhookSecret = clearWebhookSecret
          ? null
          : (_normalizeOptional(webhookSecret) ?? existing.webhookSecret);
      final nextMediaTypes = mediaTypes ?? existing.mediaTypes;

      database.execute(
        '''
        UPDATE service_instances SET
          name = ?,
          base_url = ?,
          public_url = ?,
          api_key = ?,
          webhook_secret = ?,
          media_types_json = ?,
          is_adult = ?,
          enabled = ?,
          default_root_folder = ?,
          default_quality_profile_id = ?,
          extra_json = ?,
          updated_at = ?
        WHERE id = ?;
        ''',
        <Object?>[
          name != null ? _requireText(name, 'name') : existing.name,
          nextBaseUrl,
          nextPublicUrl,
          nextApiKey,
          nextWebhookSecret,
          jsonEncode(nextMediaTypes.map((type) => type.wireValue).toList()),
          (isAdult ?? existing.isAdult) ? 1 : 0,
          (enabled ?? existing.enabled) ? 1 : 0,
          clearDefaultRootFolder
              ? null
              : (_normalizeOptional(defaultRootFolder) ??
                    existing.defaultRootFolder),
          clearDefaultQualityProfileId
              ? null
              : (defaultQualityProfileId ?? existing.defaultQualityProfileId),
          jsonEncode(extra ?? existing.extra),
          timestamp,
          id,
        ],
      );
      return _selectInstanceById(database, id)!;
    });
  }

  bool deleteInstance(String id) {
    _database.execute('DELETE FROM service_instances WHERE id = ?;', <Object?>[
      id,
    ]);
    return _database.updatedRows > 0;
  }

  // ---------------------------------------------------------------------------
  // Library Items
  // ---------------------------------------------------------------------------

  void upsertLibraryItem({
    required CanonicalMediaId id,
    Map<String, String> canonicalIds = const <String, String>{},
    required String title,
    String? subtitle,
    required bool isAdult,
    String? instanceId,
    String? playbackUrl,
    String? coverRef,
    Map<String, Object?> capabilitiesState = const <String, Object?>{},
    DateTime? updatedAt,
  }) {
    final effectiveIsAdult = isAdult || hasAdultRequestForMedia(id);
    _database.execute(
      '''
      INSERT INTO library_items (
        media_type, provider_id, external_id, canonical_ids_json, title,
        subtitle, is_adult, instance_id, playback_url, cover_ref,
        capabilities_state_json, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(media_type, provider_id, external_id) DO UPDATE SET
        canonical_ids_json = excluded.canonical_ids_json,
        title = excluded.title,
        subtitle = excluded.subtitle,
        is_adult = MAX(library_items.is_adult, excluded.is_adult),
        instance_id = excluded.instance_id,
        playback_url = excluded.playback_url,
        cover_ref = excluded.cover_ref,
        capabilities_state_json = excluded.capabilities_state_json,
        updated_at = excluded.updated_at;
      ''',
      <Object?>[
        id.mediaType.wireValue,
        id.providerId,
        id.externalId,
        jsonEncode(canonicalIds),
        _requireText(title, 'title'),
        _normalizeOptional(subtitle),
        effectiveIsAdult ? 1 : 0,
        _normalizeOptional(instanceId),
        _normalizeOptional(playbackUrl),
        _normalizeOptional(coverRef),
        jsonEncode(capabilitiesState),
        _isoNow(updatedAt),
      ],
    );
  }

  /// Permanently marks a library item as adult (`is_adult = 1`).
  void ratchetLibraryItemAdult(CanonicalMediaId mediaId, {DateTime? now}) {
    _database.execute(
      '''
      UPDATE library_items
      SET is_adult = 1, updated_at = ?
      WHERE media_type = ? AND provider_id = ? AND external_id = ?
        AND is_adult = 0;
      ''',
      <Object?>[
        _isoNow(now),
        mediaId.mediaType.wireValue,
        mediaId.providerId,
        mediaId.externalId,
      ],
    );
  }

  LibraryItemRecord? getLibraryItem(CanonicalMediaId id) {
    final rows = _database.select(
      '''
      SELECT * FROM library_items
      WHERE media_type = ? AND provider_id = ? AND external_id = ?
      LIMIT 1;
      ''',
      <Object?>[id.mediaType.wireValue, id.providerId, id.externalId],
    );
    return rows.isEmpty ? null : LibraryItemRecord.fromRow(rows.first);
  }

  List<LibraryItemRecord> listLibraryItems({
    required bool allowAdult,
    MediaType? mediaType,
    String? instanceId,
    int limit = 100,
    int offset = 0,
  }) {
    final clauses = <String>[];
    final arguments = <Object?>[];
    if (!allowAdult) {
      clauses.add('is_adult = 0');
    }
    if (mediaType != null) {
      clauses.add('media_type = ?');
      arguments.add(mediaType.wireValue);
    }
    if (instanceId != null) {
      clauses.add('instance_id = ?');
      arguments.add(instanceId);
    }
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
    arguments
      ..add(limit)
      ..add(offset);
    final rows = _database.select(
      'SELECT * FROM library_items $where ORDER BY updated_at DESC LIMIT ? OFFSET ?;',
      arguments,
    );
    return rows.map(LibraryItemRecord.fromRow).toList(growable: false);
  }

  // ---------------------------------------------------------------------------
  // Media Requests
  // ---------------------------------------------------------------------------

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
    final timestamp = createdAt.toIso8601String();
    return manager.runInImmediateTransaction((database) {
      if (enforceQuota) {
        final countRows = database.select(
          '''
          SELECT COUNT(*) AS count FROM quota_usage_events
          WHERE user_id = ? AND created_at >= ?;
          ''',
          <Object?>[
            requestedByUserId,
            quotaWindowStartUtc.toUtc().toIso8601String(),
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
      return _selectMediaRequestById(database, requestId)!;
    });
  }

  /// Atomically transitions a `pending` request to `approved`, throwing
  /// [ConflictError] if another caller already moved it out of `pending`.
  MediaRequestRecord approvePendingMediaRequest(
    int requestId, {
    DateTime? now,
  }) {
    final timestamp = _isoNow(now);
    return manager.runInImmediateTransaction((database) {
      final existing = _selectMediaRequestById(database, requestId);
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
      return _selectMediaRequestById(database, requestId)!;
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
      _selectMediaRequestById(_database, requestId);

  MediaRequestRecord? _selectMediaRequestById(
    Database database,
    int requestId,
  ) {
    final rows = database.select(
      'SELECT * FROM media_requests WHERE id = ? LIMIT 1;',
      <Object?>[requestId],
    );
    return rows.isEmpty ? null : MediaRequestRecord.fromRow(rows.first);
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
    manager.runInImmediateTransaction((database) {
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
    return manager.runInImmediateTransaction((database) {
      final existing = _selectMediaRequestById(database, requestId);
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
      return _selectMediaRequestById(database, requestId)!;
    });
  }

  // ---------------------------------------------------------------------------
  // Quota Usage Events
  // ---------------------------------------------------------------------------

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
        createdAt.toIso8601String(),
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
      <Object?>[userId, sinceUtc.toUtc().toIso8601String()],
    );
    return rows.first['count'] as int;
  }

  // ---------------------------------------------------------------------------
  // Watch Rules
  // ---------------------------------------------------------------------------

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
    return manager.runInImmediateTransaction((database) {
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
    return _pauseAdultRulesForUser(_database, userId, _isoNow(now));
  }

  int _pauseAdultRulesForUser(Database database, int userId, String timestamp) {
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
