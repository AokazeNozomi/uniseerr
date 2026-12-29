import 'package:sqlite3/sqlite3.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/media_identity.dart';
import 'auth_repository.dart';
import 'library_repository.dart';
import 'metadata_extension_repository.dart';
import 'request_repository.dart';
import 'service_instance_repository.dart';
import 'settings_repository.dart';
import 'uniseerr_models.dart';
import 'user_repository.dart';

/// SQLite WAL database and repository facade for UniSeerr.
class UniseerrDatabase {
  UniseerrDatabase._(this.manager);

  /// Maximum number of concurrent ephemeral OIDC flow states retained.
  static const int maxOidcAuthStates = AuthRepository.maxOidcAuthStates;

  final SqliteDatabaseManager manager;
  late final AuthRepository auth = AuthRepository(manager);
  late final SettingsRepository settings = SettingsRepository(manager);
  late final UserRepository users = UserRepository(manager);
  late final ServiceInstanceRepository instances = ServiceInstanceRepository(
    manager,
  );
  late final RequestRepository requests = RequestRepository(manager);
  late final LibraryRepository library = LibraryRepository(
    manager,
    hasAdultRequestForMedia: requests.hasAdultRequestForMedia,
  );
  late final MetadataExtensionRepository metadataExtensions =
      MetadataExtensionRepository(manager);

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
    DatabaseMigration(
      version: 3,
      description:
          'Add watch_rules.auto_request and watch_rule_matches dedup table',
      up: _migrateWatchRulesV3,
    ),
    DatabaseMigration(
      version: 4,
      description: 'Add metadata extension repositories, repo catalog index, installed extensions, and built-in tombstones',
      up: _migrateMetadataExtensionsV4,
    ),
    DatabaseMigration(
      version: 5,
      description: 'Add metadata_extensions.use_proxy, override_rules, blocklist_items, media_issues, and media_issue_comments',
      up: _migrateParityAndProxyV5,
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

  static void _migrateWatchRulesV3(Database database) {
    database
      ..execute('''
        ALTER TABLE watch_rules
          ADD COLUMN auto_request INTEGER NOT NULL DEFAULT 0 CHECK (auto_request IN (0, 1));
      ''')
      ..execute('''
        CREATE TABLE watch_rule_matches (
          rule_id INTEGER NOT NULL REFERENCES watch_rules(id) ON DELETE CASCADE,
          media_type TEXT NOT NULL,
          provider_id TEXT NOT NULL,
          external_id TEXT NOT NULL,
          title TEXT NOT NULL,
          seen_at TEXT NOT NULL,
          PRIMARY KEY (rule_id, media_type, provider_id, external_id)
        );
      ''')
      ..execute(
        'CREATE INDEX idx_watch_rule_matches_seen ON watch_rule_matches(rule_id, seen_at);',
      );
  }

  static void _migrateMetadataExtensionsV4(Database database) {
    database
      ..execute('''
        CREATE TABLE metadata_extension_repos (
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          url TEXT NOT NULL UNIQUE,
          enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
          last_synced_at TEXT,
          last_error TEXT,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL
        );
      ''')
      ..execute('''
        CREATE TABLE metadata_repo_entries (
          repo_id TEXT NOT NULL REFERENCES metadata_extension_repos(id) ON DELETE CASCADE,
          extension_id TEXT NOT NULL,
          name TEXT NOT NULL,
          version TEXT NOT NULL,
          description TEXT NOT NULL DEFAULT '',
          script_url TEXT NOT NULL,
          sha256 TEXT NOT NULL DEFAULT '',
          content_rating TEXT NOT NULL CHECK (content_rating IN ('safe', 'mixed', 'adult')),
          languages_json TEXT NOT NULL,
          media_json TEXT NOT NULL,
          hosts_json TEXT NOT NULL,
          covers_json TEXT NOT NULL,
          manifest_json TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          PRIMARY KEY (repo_id, extension_id)
        );
      ''')
      ..execute(
        'CREATE INDEX idx_metadata_repo_entries_extension ON metadata_repo_entries(extension_id);',
      )
      ..execute('''
        CREATE TABLE metadata_extensions (
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          version TEXT NOT NULL,
          description TEXT NOT NULL DEFAULT '',
          manifest_json TEXT NOT NULL,
          source_repo_id TEXT REFERENCES metadata_extension_repos(id) ON DELETE SET NULL,
          source_url TEXT,
          script_path TEXT,
          expected_sha256 TEXT NOT NULL,
          approved_sha256 TEXT,
          trusted_at TEXT,
          is_builtin INTEGER NOT NULL DEFAULT 0 CHECK (is_builtin IN (0, 1)),
          enabled INTEGER NOT NULL DEFAULT 0 CHECK (enabled IN (0, 1)),
          show_in_discover INTEGER NOT NULL DEFAULT 0 CHECK (show_in_discover IN (0, 1)),
          settings_json TEXT NOT NULL DEFAULT '{}',
          content_rating TEXT NOT NULL CHECK (content_rating IN ('safe', 'mixed', 'adult')),
          languages_json TEXT NOT NULL,
          media_json TEXT NOT NULL,
          hosts_json TEXT NOT NULL,
          covers_json TEXT NOT NULL,
          last_error TEXT,
          installed_at TEXT NOT NULL,
          updated_at TEXT NOT NULL
        );
      ''')
      ..execute(
        'CREATE INDEX idx_metadata_extensions_enabled_discover ON metadata_extensions(enabled, show_in_discover);',
      )
      ..execute('''
        CREATE TABLE metadata_builtin_tombstones (
          id TEXT PRIMARY KEY,
          removed_at TEXT NOT NULL
        );
      ''');
  }

  static void _migrateParityAndProxyV5(Database database) {
    database
      ..execute('''
        ALTER TABLE metadata_extensions
          ADD COLUMN use_proxy INTEGER CHECK (use_proxy IS NULL OR use_proxy IN (0, 1));
      ''')
      ..execute('''
        CREATE TABLE override_rules (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          name TEXT NOT NULL,
          priority INTEGER NOT NULL DEFAULT 100,
          enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
          conditions_json TEXT NOT NULL,
          actions_json TEXT NOT NULL,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL
        );
      ''')
      ..execute(
        'CREATE INDEX idx_override_rules_priority ON override_rules(priority, id);',
      )
      ..execute('''
        CREATE TABLE blocklist_items (
          media_type TEXT NOT NULL,
          provider_id TEXT NOT NULL,
          external_id TEXT NOT NULL,
          title TEXT NOT NULL,
          is_adult INTEGER NOT NULL DEFAULT 0 CHECK (is_adult IN (0, 1)),
          reason TEXT,
          blocked_by_user_id INTEGER REFERENCES users(id) ON DELETE SET NULL,
          created_at TEXT NOT NULL,
          PRIMARY KEY (media_type, provider_id, external_id)
        );
      ''')
      ..execute(
        'CREATE INDEX idx_blocklist_adult_created ON blocklist_items(is_adult, created_at);',
      )
      ..execute('''
        CREATE TABLE media_issues (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          media_type TEXT NOT NULL,
          provider_id TEXT NOT NULL,
          external_id TEXT NOT NULL,
          title TEXT NOT NULL,
          is_adult INTEGER NOT NULL DEFAULT 0 CHECK (is_adult IN (0, 1)),
          issue_type TEXT NOT NULL CHECK (issue_type IN ('video', 'audio', 'subtitles', 'other')),
          status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'resolved')),
          problem_season INTEGER,
          problem_episode INTEGER,
          created_by_user_id INTEGER REFERENCES users(id) ON DELETE SET NULL,
          resolved_by_user_id INTEGER REFERENCES users(id) ON DELETE SET NULL,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          resolved_at TEXT
        );
      ''')
      ..execute(
        'CREATE INDEX idx_media_issues_status_adult_updated ON media_issues(status, is_adult, updated_at);',
      )
      ..execute(
        'CREATE INDEX idx_media_issues_identity ON media_issues(media_type, provider_id, external_id);',
      )
      ..execute('''
        CREATE TABLE media_issue_comments (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          issue_id INTEGER NOT NULL REFERENCES media_issues(id) ON DELETE CASCADE,
          user_id INTEGER REFERENCES users(id) ON DELETE SET NULL,
          message TEXT NOT NULL,
          created_at TEXT NOT NULL
        );
      ''')
      ..execute(
        'CREATE INDEX idx_media_issue_comments_issue_created ON media_issue_comments(issue_id, created_at);',
      );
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
  }) => auth.createSession(
    tokenHash: tokenHash,
    userId: userId,
    expiresAt: expiresAt,
    now: now,
  );

  SessionRecord? getSession(String tokenHash, {DateTime? now}) =>
      auth.getSession(tokenHash, now: now);

  void deleteSession(String tokenHash) => auth.deleteSession(tokenHash);

  void deleteSessionsForUser(int userId) => auth.deleteSessionsForUser(userId);

  int deleteExpiredSessions({DateTime? now}) =>
      auth.deleteExpiredSessions(now: now);

  // ---------------------------------------------------------------------------
  // API Keys
  // ---------------------------------------------------------------------------

  ApiKeyRecord createApiKey({
    required int userId,
    required String name,
    required String keyPrefix,
    required String keyHash,
    DateTime? now,
  }) => auth.createApiKey(
    userId: userId,
    name: name,
    keyPrefix: keyPrefix,
    keyHash: keyHash,
    now: now,
  );

  ApiKeyRecord? getApiKeyByHash(String keyHash) =>
      auth.getApiKeyByHash(keyHash);

  List<ApiKeyRecord> listApiKeysForUser(int userId) =>
      auth.listApiKeysForUser(userId);

  void touchApiKeyLastUsed(int apiKeyId, {DateTime? now}) =>
      auth.touchApiKeyLastUsed(apiKeyId, now: now);

  bool deleteApiKey(int apiKeyId, {int? userId}) =>
      auth.deleteApiKey(apiKeyId, userId: userId);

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
  }) => auth.insertOidcAuthState(
    stateHash: stateHash,
    nonce: nonce,
    codeVerifier: codeVerifier,
    browserBindingHash: browserBindingHash,
    redirectPath: redirectPath,
    expiresAt: expiresAt,
    now: now,
  );

  /// Atomically consumes and removes an OIDC flow state, returning `null` if
  /// missing or expired.
  OidcAuthStateRecord? consumeOidcAuthState(
    String stateHash, {
    DateTime? now,
  }) => auth.consumeOidcAuthState(stateHash, now: now);

  /// Returns the current number of stored OIDC auth states.
  int countOidcAuthStates() => auth.countOidcAuthStates();

  // ---------------------------------------------------------------------------
  // Application Settings
  // ---------------------------------------------------------------------------

  String? getSetting(String key) => settings.getSetting(key);

  void setSetting(String key, String value, {DateTime? now}) =>
      settings.setSetting(key, value, now: now);

  void deleteSetting(String key) => settings.deleteSetting(key);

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

  LibraryItemRecord? findMatchingLibraryItemForRequest(
    MediaRequestRecord request,
  ) => library.findMatchingLibraryItemForRequest(request);

  int countLibraryItems({
    required bool allowAdult,
    MediaType? mediaType,
    String? instanceId,
    String? query,
  }) => library.countLibraryItems(
    allowAdult: allowAdult,
    mediaType: mediaType,
    instanceId: instanceId,
    query: query,
  );

  List<LibraryItemRecord> listLibraryItems({
    required bool allowAdult,
    MediaType? mediaType,
    String? instanceId,
    String? query,
    String sort = 'recent',
    int limit = 100,
    int offset = 0,
  }) => library.listLibraryItems(
    allowAdult: allowAdult,
    mediaType: mediaType,
    instanceId: instanceId,
    query: query,
    sort: sort,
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
    Map<String, Object?>? releaseOverride,
    Map<String, Object?> options = const <String, Object?>{},
    DateTime? now,
  }) => requests.createMediaRequestWithQuota(
    mediaId: mediaId,
    title: title,
    isAdult: isAdult,
    allowAdult: allowAdult,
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

  List<MediaRequestRecord> listActiveRequestsForMedia(
    CanonicalMediaId mediaId, {
    required bool allowAdult,
  }) => requests.listActiveRequestsForMedia(mediaId, allowAdult: allowAdult);

  List<MediaRequestRecord> listActiveMediaRequests() =>
      requests.listActiveMediaRequests();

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
  }) => requests.transitionIfAccepted(
    requestId,
    predicate: predicate,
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
}
