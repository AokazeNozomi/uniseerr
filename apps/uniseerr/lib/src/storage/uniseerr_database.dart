import 'package:sqlite3/sqlite3.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/media_identity.dart';
import 'library_repository.dart';
import 'request_repository.dart';
import 'service_instance_repository.dart';
import 'storage_helpers.dart';
import 'uniseerr_models.dart';
import 'user_repository.dart';
import 'watch_rule_repository.dart';

/// SQLite WAL database and repository facade for UniSeerr.
class UniseerrDatabase {
  UniseerrDatabase._(this.manager);

  /// Maximum number of concurrent ephemeral OIDC flow states retained.
  static const int maxOidcAuthStates = 1000;

  final SqliteDatabaseManager manager;
  late final UserRepository users = UserRepository(manager);
  late final ServiceInstanceRepository instances = ServiceInstanceRepository(
    manager,
  );
  late final RequestRepository requests = RequestRepository(manager);
  late final LibraryRepository library = LibraryRepository(
    manager,
    hasAdultRequestForMedia: requests.hasAdultRequestForMedia,
  );
  late final WatchRuleRepository watchRules = WatchRuleRepository(manager);

  Database get _database => manager.database;

  static final List<DatabaseMigration> _migrations = <DatabaseMigration>[
    DatabaseMigration(
      version: 1,
      description: 'Create UniSeerr v1 schema',
      up: _createSchemaV1,
    ),
    DatabaseMigration(
      version: 2,
      description: 'Normalize pre-upgrade millisecond UTC timestamps to microsecond width',
      up: _normalizeTimestampsV2,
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

  /// Opens an isolated in-memory database with current schema applied.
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

  static void _normalizeTimestampsV2(Database database) {
    const columnsByTable = <String, List<String>>{
      'users': <String>['created_at', 'updated_at'],
      'sessions': <String>['expires_at', 'created_at'],
      'api_keys': <String>['last_used_at', 'created_at'],
      'oidc_auth_states': <String>['expires_at', 'created_at'],
      'app_settings': <String>['updated_at'],
      'service_instances': <String>['created_at', 'updated_at'],
      'library_items': <String>['updated_at'],
      'media_requests': <String>['created_at', 'updated_at'],
      'quota_usage_events': <String>['created_at'],
      'watch_rules': <String>['last_checked_at', 'created_at', 'updated_at'],
    };
    for (final entry in columnsByTable.entries) {
      final table = entry.key;
      for (final column in entry.value) {
        database.execute('''
          UPDATE $table
          SET $column = substr($column, 1, 23) || '000Z'
          WHERE length($column) = 24
            AND $column LIKE '____-__-__T__:__:__.___Z';
          ''');
      }
    }
  }

  /// Closes the underlying SQLite connection.
  void close() => manager.close();

  // ---------------------------------------------------------------------------
  // Users
  // ---------------------------------------------------------------------------

  int countUsers() => users.countUsers();

  UserRecord createInitialAdmin({
    required String username,
    required String displayName,
    String? email,
    String? passwordHash,
    bool allowAdult = false,
    String? oidcIssuer,
    String? oidcSubject,
    DateTime? now,
  }) => users.createInitialAdmin(
    username: username,
    displayName: displayName,
    email: email,
    passwordHash: passwordHash,
    allowAdult: allowAdult,
    oidcIssuer: oidcIssuer,
    oidcSubject: oidcSubject,
    now: now,
  );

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
  }) => users.createUser(
    username: username,
    displayName: displayName,
    email: email,
    passwordHash: passwordHash,
    role: role,
    allowAdult: allowAdult,
    oidcIssuer: oidcIssuer,
    oidcSubject: oidcSubject,
    autoApprove: autoApprove,
    quotaLimit: quotaLimit,
    quotaWindowDays: quotaWindowDays,
    isActive: isActive,
    now: now,
  );

  UserRecord? getUserById(int userId) => users.getUserById(userId);

  UserRecord? getUserByUsername(String username) =>
      users.getUserByUsername(username);

  UserRecord? getUserByOidcIdentity({
    required String issuer,
    required String subject,
  }) => users.getUserByOidcIdentity(issuer: issuer, subject: subject);

  List<UserRecord> listUsers() => users.listUsers();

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
  }) => users.updateUser(
    userId,
    displayName: displayName,
    email: email,
    clearEmail: clearEmail,
    passwordHash: passwordHash,
    role: role,
    allowAdult: allowAdult,
    autoApprove: autoApprove,
    quotaLimit: quotaLimit,
    clearQuotaLimit: clearQuotaLimit,
    quotaWindowDays: quotaWindowDays,
    isActive: isActive,
    now: now,
  );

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

  void touchApiKeyLastUsed(int apiKeyId, {DateTime? now}) {
    _database.execute(
      'UPDATE api_keys SET last_used_at = ? WHERE id = ?;',
      <Object?>[sqliteUtcNow(now), apiKeyId],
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

  void setSetting(String key, String value, {DateTime? now}) {
    _database.execute(
      '''
      INSERT INTO app_settings (key, value, updated_at)
      VALUES (?, ?, ?)
      ON CONFLICT(key) DO UPDATE SET
        value = excluded.value,
        updated_at = excluded.updated_at;
      ''',
      <Object?>[requireNonEmptyText(key, 'key'), value, sqliteUtcNow(now)],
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
  }) => instances.createInstance(
    id: id,
    kind: kind,
    name: name,
    baseUrl: baseUrl,
    publicUrl: publicUrl,
    apiKey: apiKey,
    webhookSecret: webhookSecret,
    mediaTypes: mediaTypes,
    isAdult: isAdult,
    enabled: enabled,
    defaultRootFolder: defaultRootFolder,
    defaultQualityProfileId: defaultQualityProfileId,
    extra: extra,
    now: now,
  );

  ServiceInstanceRecord? getInstanceById(String id) =>
      instances.getInstanceById(id);

  List<ServiceInstanceRecord> listInstances({
    ServiceInstanceKind? kind,
    bool? enabled,
  }) => instances.listInstances(kind: kind, enabled: enabled);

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
  }) => instances.updateInstance(
    id,
    name: name,
    baseUrl: baseUrl,
    publicUrl: publicUrl,
    clearPublicUrl: clearPublicUrl,
    apiKey: apiKey,
    clearApiKey: clearApiKey,
    webhookSecret: webhookSecret,
    clearWebhookSecret: clearWebhookSecret,
    mediaTypes: mediaTypes,
    isAdult: isAdult,
    enabled: enabled,
    defaultRootFolder: defaultRootFolder,
    clearDefaultRootFolder: clearDefaultRootFolder,
    defaultQualityProfileId: defaultQualityProfileId,
    clearDefaultQualityProfileId: clearDefaultQualityProfileId,
    extra: extra,
    now: now,
  );

  bool deleteInstance(String id) => instances.deleteInstance(id);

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
  }) => library.upsertLibraryItem(
    id: id,
    canonicalIds: canonicalIds,
    title: title,
    subtitle: subtitle,
    isAdult: isAdult,
    instanceId: instanceId,
    playbackUrl: playbackUrl,
    coverRef: coverRef,
    capabilitiesState: capabilitiesState,
    updatedAt: updatedAt,
  );

  void ratchetLibraryItemAdult(CanonicalMediaId mediaId, {DateTime? now}) =>
      library.ratchetLibraryItemAdult(mediaId, now: now);

  LibraryItemRecord? getLibraryItem(CanonicalMediaId id) =>
      library.getLibraryItem(id);

  List<LibraryItemRecord> listLibraryItems({
    required bool allowAdult,
    MediaType? mediaType,
    String? instanceId,
    int limit = 100,
    int offset = 0,
  }) => library.listLibraryItems(
    allowAdult: allowAdult,
    mediaType: mediaType,
    instanceId: instanceId,
    limit: limit,
    offset: offset,
  );

  // ---------------------------------------------------------------------------
  // Media Requests
  // ---------------------------------------------------------------------------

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
  }) => requests.createMediaRequestWithQuota(
    mediaId: mediaId,
    title: title,
    isAdult: isAdult,
    requestedByUserId: requestedByUserId,
    enforceQuota: enforceQuota,
    quotaLimit: quotaLimit,
    quotaWindowStartUtc: quotaWindowStartUtc,
    status: status,
    fulfillmentInstanceId: fulfillmentInstanceId,
    remoteRequestId: remoteRequestId,
    progressPercent: progressPercent,
    stage: stage,
    message: message,
    error: error,
    releaseOverride: releaseOverride,
    options: options,
    now: now,
  );

  MediaRequestRecord approvePendingMediaRequest(
    int requestId, {
    DateTime? now,
  }) => requests.approvePendingMediaRequest(requestId, now: now);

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
  }) => requests.createMediaRequest(
    mediaId: mediaId,
    title: title,
    isAdult: isAdult,
    requestedByUserId: requestedByUserId,
    status: status,
    fulfillmentInstanceId: fulfillmentInstanceId,
    remoteRequestId: remoteRequestId,
    progressPercent: progressPercent,
    stage: stage,
    message: message,
    error: error,
    releaseOverride: releaseOverride,
    options: options,
    now: now,
  );

  MediaRequestRecord? getMediaRequestById(int requestId) =>
      requests.getMediaRequestById(requestId);

  MediaRequestRecord? getMediaRequestByRemote({
    required String fulfillmentInstanceId,
    required String remoteRequestId,
  }) => requests.getMediaRequestByRemote(
    fulfillmentInstanceId: fulfillmentInstanceId,
    remoteRequestId: remoteRequestId,
  );

  MediaRequestRecord? findActiveRequestForMedia(
    CanonicalMediaId mediaId, {
    required bool allowAdult,
  }) => requests.findActiveRequestForMedia(mediaId, allowAdult: allowAdult);

  bool hasAdultRequestForMedia(CanonicalMediaId mediaId) =>
      requests.hasAdultRequestForMedia(mediaId);

  void ratchetRequestAdult(int requestId, {DateTime? now}) =>
      requests.ratchetRequestAdult(requestId, now: now);

  void ratchetInstanceAdultData(String instanceId, {DateTime? now}) =>
      requests.ratchetInstanceAdultData(instanceId, now: now);

  List<MediaRequestRecord> listMediaRequests({
    required bool allowAdult,
    int? requestedByUserId,
    RequestStatus? status,
    int limit = 100,
    int offset = 0,
  }) => requests.listMediaRequests(
    allowAdult: allowAdult,
    requestedByUserId: requestedByUserId,
    status: status,
    limit: limit,
    offset: offset,
  );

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
  }) => requests.updateMediaRequest(
    requestId,
    status: status,
    fulfillmentInstanceId: fulfillmentInstanceId,
    remoteRequestId: remoteRequestId,
    progressPercent: progressPercent,
    stage: stage,
    message: message,
    clearMessage: clearMessage,
    error: error,
    clearError: clearError,
    now: now,
  );

  MediaRequestRecord? transitionIfAccepted(
    int requestId, {
    required bool Function(MediaRequestRecord current) predicate,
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
  }) => requests.transitionIfAccepted(
    requestId,
    predicate: predicate,
    status: status,
    fulfillmentInstanceId: fulfillmentInstanceId,
    remoteRequestId: remoteRequestId,
    progressPercent: progressPercent,
    stage: stage,
    message: message,
    clearMessage: clearMessage,
    error: error,
    clearError: clearError,
    now: now,
  );

  // ---------------------------------------------------------------------------
  // Quota Usage Events
  // ---------------------------------------------------------------------------

  QuotaUsageEventRecord recordQuotaEvent({
    required int userId,
    required MediaType mediaType,
    int? requestId,
    DateTime? now,
  }) => requests.recordQuotaEvent(
    userId: userId,
    mediaType: mediaType,
    requestId: requestId,
    now: now,
  );

  int countQuotaEventsSince(int userId, DateTime sinceUtc) =>
      requests.countQuotaEventsSince(userId, sinceUtc);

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
  }) => watchRules.createWatchRule(
    userId: userId,
    name: name,
    mediaType: mediaType,
    providerId: providerId,
    query: query,
    maxPages: maxPages,
    isAdult: isAdult,
    enabled: enabled,
    now: now,
  );

  WatchRuleRecord? getWatchRuleById(int ruleId) =>
      watchRules.getWatchRuleById(ruleId);

  WatchRuleRecord? updateWatchRule(
    int id, {
    String? name,
    String? query,
    int? maxPages,
    bool? isAdult,
    bool? enabled,
    bool? autoPaused,
    DateTime? now,
  }) => watchRules.updateWatchRule(
    id,
    name: name,
    query: query,
    maxPages: maxPages,
    isAdult: isAdult,
    enabled: enabled,
    autoPaused: autoPaused,
    now: now,
  );

  void touchWatchRuleChecked(int id, DateTime checkedAt) =>
      watchRules.touchWatchRuleChecked(id, checkedAt);

  List<WatchRuleRecord> listWatchRules({
    int? userId,
    bool? allowAdult,
    bool? enabledOnly,
  }) => watchRules.listWatchRules(
    userId: userId,
    allowAdult: allowAdult,
    enabledOnly: enabledOnly,
  );

  int pauseAdultRulesForUser(int userId, {DateTime? now}) =>
      watchRules.pauseAdultRulesForUser(userId, now: now);

  int pauseAllAdultRules({DateTime? now}) =>
      watchRules.pauseAllAdultRules(now: now);

  bool deleteWatchRule(int ruleId, {int? userId}) =>
      watchRules.deleteWatchRule(ruleId, userId: userId);
}
