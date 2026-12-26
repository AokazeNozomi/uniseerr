import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'phonarr_models.dart';

/// Versioned SQLite migrations for `Phonarr.db`.
final List<DatabaseMigration> phonarrMigrations = <DatabaseMigration>[
  DatabaseMigration(
    version: 1,
    description: 'Initial Phonarr schema',
    up: (Database database) {
      database
        ..execute('''
          CREATE TABLE admin_account (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            username TEXT NOT NULL,
            password_hash TEXT NOT NULL,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL
          );
        ''')
        ..execute('''
          CREATE TABLE admin_sessions (
            token_hash TEXT PRIMARY KEY,
            username TEXT NOT NULL,
            expires_at TEXT NOT NULL,
            created_at TEXT NOT NULL
          );
        ''')
        ..execute('''
          CREATE TABLE app_settings (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL,
            updated_at TEXT NOT NULL
          );
        ''')
        ..execute('''
          CREATE TABLE extension_repos (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            index_url TEXT NOT NULL UNIQUE,
            enabled INTEGER NOT NULL DEFAULT 1,
            last_synced_at TEXT,
            created_at TEXT NOT NULL
          );
        ''')
        ..execute('''
          CREATE TABLE installed_extensions (
            id TEXT PRIMARY KEY,
            repo_id TEXT NOT NULL,
            name TEXT NOT NULL,
            version TEXT NOT NULL,
            download_url TEXT NOT NULL,
            sha256 TEXT NOT NULL,
            approved_sha256 TEXT,
            status TEXT NOT NULL,
            allowed_hosts_json TEXT NOT NULL,
            jp_proxy_policy TEXT NOT NULL,
            content_rating TEXT NOT NULL,
            capabilities_json TEXT NOT NULL,
            settings_json TEXT NOT NULL,
            artifact_path TEXT,
            updated_at TEXT NOT NULL
          );
        ''')
        ..execute('''
          CREATE TABLE asmr_works (
            external_id TEXT NOT NULL,
            provider_id TEXT NOT NULL,
            rj_code TEXT,
            title TEXT NOT NULL,
            circle TEXT,
            voice_actors_json TEXT NOT NULL,
            tags_json TEXT NOT NULL,
            is_adult INTEGER NOT NULL DEFAULT 0,
            relative_path TEXT NOT NULL,
            track_count INTEGER NOT NULL DEFAULT 0,
            has_scripts INTEGER NOT NULL DEFAULT 0,
            has_extras INTEGER NOT NULL DEFAULT 0,
            extras_count INTEGER NOT NULL DEFAULT 0,
            jellyfin_item_id TEXT,
            updated_at TEXT NOT NULL,
            PRIMARY KEY (provider_id, external_id)
          );
        ''')
        ..execute('''
          CREATE TABLE fulfillment_requests (
            remote_request_id TEXT PRIMARY KEY,
            uniseerr_request_id INTEGER,
            provider_id TEXT NOT NULL,
            external_id TEXT NOT NULL,
            title TEXT NOT NULL,
            requested_by TEXT NOT NULL,
            requested_by_user_id INTEGER,
            status TEXT NOT NULL,
            progress_percent REAL NOT NULL DEFAULT 0,
            stage TEXT NOT NULL,
            message TEXT,
            error TEXT,
            library_external_id TEXT,
            download_client TEXT,
            download_id TEXT,
            is_adult INTEGER NOT NULL DEFAULT 0,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL
          );
        ''')
        ..execute('''
          CREATE TABLE job_queue (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            job_type TEXT NOT NULL,
            payload_json TEXT NOT NULL,
            status TEXT NOT NULL,
            attempts INTEGER NOT NULL DEFAULT 0,
            max_attempts INTEGER NOT NULL DEFAULT 3,
            next_run_at TEXT NOT NULL,
            last_error TEXT,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL
          );
        ''')
        ..execute(
          'CREATE INDEX idx_job_queue_status_next_run '
          'ON job_queue (status, next_run_at);',
        )
        ..execute(
          'CREATE INDEX idx_asmr_works_external_id '
          'ON asmr_works (external_id);',
        );
    },
  ),
  DatabaseMigration(
    version: 2,
    description: 'Provider-neutral work code',
    up: (database) {
      database.execute(
        'ALTER TABLE asmr_works RENAME COLUMN rj_code TO work_code',
      );
    },
  ),
];

/// Cohesive persistence facade over `Phonarr.db` exposing typed repositories.
final class PhonarrDatabase {
  PhonarrDatabase._(this.manager)
    : auth = AuthRepository(manager),
      settings = SettingsRepository(manager),
      extensions = ExtensionRepositoryStore(manager),
      works = AsmrWorkRepository(manager),
      requests = FulfillmentRequestRepository(manager),
      jobs = JobQueueRepository(manager);

  /// Opens (or creates) a persistent SQLite database at [filePath] and runs
  /// pending migrations.
  factory PhonarrDatabase.open(String filePath) {
    final manager = SqliteDatabaseManager.open(filePath);
    try {
      manager.migrate(phonarrMigrations);
      return PhonarrDatabase._(manager);
    } catch (_) {
      manager.close();
      rethrow;
    }
  }

  /// Opens an isolated in-memory SQLite database and runs pending migrations.
  factory PhonarrDatabase.inMemory() {
    final manager = SqliteDatabaseManager.inMemory();
    try {
      manager.migrate(phonarrMigrations);
      return PhonarrDatabase._(manager);
    } catch (_) {
      manager.close();
      rethrow;
    }
  }

  final SqliteDatabaseManager manager;
  final AuthRepository auth;
  final SettingsRepository settings;
  final ExtensionRepositoryStore extensions;
  final AsmrWorkRepository works;
  final FulfillmentRequestRepository requests;
  final JobQueueRepository jobs;

  void close() => manager.close();
}

/// Phonarr-specific extensions over shared [SettingsRepository].
extension PhonarrSettingsRepositoryExtension on SettingsRepository {
  /// Returns the normalized persisted `defaultLrcMode` (`en-only` or
  /// `bilingual`), or `null` when unset or invalid.
  String? getDefaultLrcMode() {
    final raw = get('defaultLrcMode')?.trim().toLowerCase();
    if (raw == null || raw.isEmpty) {
      return null;
    }
    if (raw == 'en' || raw == 'en-only') {
      return 'en-only';
    }
    if (raw == 'bilingual') {
      return 'bilingual';
    }
    return null;
  }
}

/// Repository for `extension_repos` and `installed_extensions` (TrustGate).
final class ExtensionRepositoryStore {
  const ExtensionRepositoryStore(this._manager);

  final SqliteDatabaseManager _manager;

  List<ExtensionRepository> listRepositories() {
    final rows = _manager.database.select(
      'SELECT id, name, index_url, enabled, last_synced_at, created_at '
      'FROM extension_repos ORDER BY name ASC;',
    );
    return rows.map(_mapRepository).toList(growable: false);
  }

  ExtensionRepository? getRepository(String id) {
    final rows = _manager.database.select(
      'SELECT id, name, index_url, enabled, last_synced_at, created_at '
      'FROM extension_repos WHERE id = ? LIMIT 1;',
      <Object?>[id],
    );
    if (rows.isEmpty) {
      return null;
    }
    return _mapRepository(rows.first);
  }

  void upsertRepository(ExtensionRepository repository) {
    _manager.database.execute(
      'INSERT INTO extension_repos (id, name, index_url, enabled, last_synced_at, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET '
      'name = excluded.name, index_url = excluded.index_url, '
      'enabled = excluded.enabled, last_synced_at = excluded.last_synced_at;',
      <Object?>[
        repository.id,
        repository.name,
        repository.indexUrl,
        repository.enabled ? 1 : 0,
        repository.lastSyncedAt,
        repository.createdAt,
      ],
    );
  }

  void markRepositorySynced(String id) {
    _manager.database.execute(
      'UPDATE extension_repos SET last_synced_at = ? WHERE id = ?;',
      <Object?>[_utcNowIso(), id],
    );
  }

  void deleteRepository(String id) {
    _manager.runInImmediateTransaction((database) {
      database
        ..execute(
          'DELETE FROM installed_extensions WHERE repo_id = ?;',
          <Object?>[id],
        )
        ..execute('DELETE FROM extension_repos WHERE id = ?;', <Object?>[id]);
    });
  }

  List<InstalledExtension> listExtensions({ExtensionStatus? status}) {
    final rows = status == null
        ? _manager.database.select(
            'SELECT * FROM installed_extensions ORDER BY name ASC;',
          )
        : _manager.database.select(
            'SELECT * FROM installed_extensions WHERE status = ? ORDER BY name ASC;',
            <Object?>[status.wireValue],
          );
    return rows.map(_mapExtension).toList(growable: false);
  }

  InstalledExtension? getExtension(String id) {
    final rows = _manager.database.select(
      'SELECT * FROM installed_extensions WHERE id = ? LIMIT 1;',
      <Object?>[id],
    );
    if (rows.isEmpty) {
      return null;
    }
    return _mapExtension(rows.first);
  }

  /// Inserts or updates a manifest entry while preserving the TrustGate:
  /// - Rejects cross-repository hijacking of an existing extension `id`.
  /// - New extensions always start in [ExtensionStatus.pendingApproval].
  /// - Previously approved extensions whose `sha256`, normalized
  ///   `allowedHosts`, `jpProxyPolicy`, or `downloadUrl` changes transition to
  ///   [ExtensionStatus.digestChanged] and clear `artifact_path` until an
  ///   administrator explicitly re-installs and re-approves.
  InstalledExtension upsertDiscoveredExtension({
    required String id,
    required String repoId,
    required String name,
    required String version,
    required String downloadUrl,
    required String sha256,
    required List<String> allowedHosts,
    required JpProxyPolicy jpProxyPolicy,
    required String contentRating,
    required List<String> capabilities,
  }) {
    final normalizedDigest = sha256.trim().toLowerCase();
    final normalizedAllowedHosts = canonicalizeAllowedHosts(allowedHosts);
    final now = _utcNowIso();
    return _manager.runInImmediateTransaction((database) {
      final existingRows = database.select(
        'SELECT * FROM installed_extensions WHERE id = ? LIMIT 1;',
        <Object?>[id],
      );
      if (existingRows.isEmpty) {
        database.execute(
          'INSERT INTO installed_extensions ('
          '  id, repo_id, name, version, download_url, sha256, approved_sha256, '
          '  status, allowed_hosts_json, jp_proxy_policy, content_rating, '
          '  capabilities_json, settings_json, artifact_path, updated_at'
          ') VALUES (?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, NULL, ?);',
          <Object?>[
            id,
            repoId,
            name,
            version,
            downloadUrl,
            normalizedDigest,
            ExtensionStatus.pendingApproval.wireValue,
            jsonEncode(normalizedAllowedHosts),
            jpProxyPolicy.wireValue,
            contentRating,
            jsonEncode(capabilities),
            '{}',
            now,
          ],
        );
      } else {
        final existing = _mapExtension(existingRows.first);
        if (existing.repoId != repoId) {
          throw ConflictError(
            'Extension "$id" is already owned by repository "${existing.repoId}" '
            'and cannot be overwritten by "$repoId".',
          );
        }
        final existingAllowedHosts = canonicalizeAllowedHosts(
          existing.allowedHosts,
        );
        final trustChanged =
            existing.sha256 != normalizedDigest ||
            (existing.approvedSha256 != null &&
                existing.approvedSha256 != normalizedDigest) ||
            !_sameStringList(existingAllowedHosts, normalizedAllowedHosts) ||
            existing.jpProxyPolicy != jpProxyPolicy ||
            existing.downloadUrl != downloadUrl;
        final nextStatus = trustChanged
            ? ((existing.status == ExtensionStatus.approved ||
                      existing.approvedSha256 != null)
                  ? ExtensionStatus.digestChanged
                  : ExtensionStatus.pendingApproval)
            : existing.status;
        final nextArtifactPath = trustChanged ? null : existing.artifactPath;
        database.execute(
          'UPDATE installed_extensions SET '
          '  repo_id = ?, name = ?, version = ?, download_url = ?, sha256 = ?, '
          '  status = ?, allowed_hosts_json = ?, jp_proxy_policy = ?, '
          '  content_rating = ?, capabilities_json = ?, artifact_path = ?, '
          '  updated_at = ? '
          'WHERE id = ?;',
          <Object?>[
            repoId,
            name,
            version,
            downloadUrl,
            normalizedDigest,
            nextStatus.wireValue,
            jsonEncode(normalizedAllowedHosts),
            jpProxyPolicy.wireValue,
            contentRating,
            jsonEncode(capabilities),
            nextArtifactPath,
            now,
            id,
          ],
        );
      }
      final savedRows = database.select(
        'SELECT * FROM installed_extensions WHERE id = ? LIMIT 1;',
        <Object?>[id],
      );
      return _mapExtension(savedRows.first);
    });
  }

  void setArtifactPath(String id, String artifactPath) {
    _manager.database.execute(
      'UPDATE installed_extensions SET artifact_path = ?, updated_at = ? '
      'WHERE id = ?;',
      <Object?>[artifactPath, _utcNowIso(), id],
    );
  }

  void approveExtension(String id, String verifiedSha256) {
    _manager.database.execute(
      'UPDATE installed_extensions SET '
      '  approved_sha256 = ?, status = ?, updated_at = ? '
      'WHERE id = ?;',
      <Object?>[
        verifiedSha256.trim().toLowerCase(),
        ExtensionStatus.approved.wireValue,
        _utcNowIso(),
        id,
      ],
    );
  }

  void setStatus(String id, ExtensionStatus status) {
    _manager.database.execute(
      'UPDATE installed_extensions SET status = ?, updated_at = ? WHERE id = ?;',
      <Object?>[status.wireValue, _utcNowIso(), id],
    );
  }

  void updateSettings(String id, Map<String, Object?> settings) {
    _manager.database.execute(
      'UPDATE installed_extensions SET settings_json = ?, updated_at = ? '
      'WHERE id = ?;',
      <Object?>[jsonEncode(settings), _utcNowIso(), id],
    );
  }

  static ExtensionRepository _mapRepository(Row row) => ExtensionRepository(
    id: row['id'] as String,
    name: row['name'] as String,
    indexUrl: row['index_url'] as String,
    enabled: (row['enabled'] as int) != 0,
    lastSyncedAt: row['last_synced_at'] as String?,
    createdAt: row['created_at'] as String,
  );

  static InstalledExtension _mapExtension(Row row) => InstalledExtension(
    id: row['id'] as String,
    repoId: row['repo_id'] as String,
    name: row['name'] as String,
    version: row['version'] as String,
    downloadUrl: row['download_url'] as String,
    sha256: row['sha256'] as String,
    approvedSha256: row['approved_sha256'] as String?,
    status: ExtensionStatus.fromWireValue(row['status'] as String),
    allowedHosts: _decodeStringList(row['allowed_hosts_json'] as String),
    jpProxyPolicy: JpProxyPolicy.fromWireValue(
      row['jp_proxy_policy'] as String,
    ),
    contentRating: row['content_rating'] as String,
    capabilities: _decodeStringList(row['capabilities_json'] as String),
    settings: _decodeObjectMap(row['settings_json'] as String),
    artifactPath: row['artifact_path'] as String?,
    updatedAt: row['updated_at'] as String,
  );
}

/// Repository for `asmr_works`.
final class AsmrWorkRepository {
  const AsmrWorkRepository(this._manager);

  final SqliteDatabaseManager _manager;

  void upsert(AsmrWorkRecord work) {
    _manager.database.execute(
      'INSERT INTO asmr_works ('
      '  external_id, provider_id, work_code, title, circle, voice_actors_json, '
      '  tags_json, is_adult, relative_path, track_count, has_scripts, '
      '  has_extras, extras_count, jellyfin_item_id, updated_at'
      ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(provider_id, external_id) DO UPDATE SET '
      '  work_code = excluded.work_code, title = excluded.title, '
      '  circle = excluded.circle, voice_actors_json = excluded.voice_actors_json, '
      '  tags_json = excluded.tags_json, is_adult = excluded.is_adult, '
      '  relative_path = excluded.relative_path, track_count = excluded.track_count, '
      '  has_scripts = excluded.has_scripts, has_extras = excluded.has_extras, '
      '  extras_count = excluded.extras_count, '
      '  jellyfin_item_id = COALESCE(excluded.jellyfin_item_id, asmr_works.jellyfin_item_id), '
      '  updated_at = excluded.updated_at;',
      <Object?>[
        work.externalId,
        work.providerId,
        work.workCode,
        work.title,
        work.circle,
        jsonEncode(work.voiceActors),
        jsonEncode(work.tags),
        work.isAdult ? 1 : 0,
        work.relativePath,
        work.trackCount,
        work.hasScripts ? 1 : 0,
        work.hasExtras ? 1 : 0,
        work.extrasCount,
        work.jellyfinItemId,
        work.updatedAt,
      ],
    );
  }

  List<AsmrWorkRecord> list({int limit = 50, int offset = 0}) {
    final rows = _manager.database.select(
      'SELECT * FROM asmr_works ORDER BY updated_at DESC LIMIT ? OFFSET ?;',
      <Object?>[limit, offset],
    );
    return rows.map(_mapWork).toList(growable: false);
  }

  AsmrWorkRecord? findByExternalId(String externalId) {
    final rows = _manager.database.select(
      'SELECT * FROM asmr_works WHERE external_id = ? '
      'ORDER BY updated_at DESC, provider_id ASC LIMIT 1;',
      <Object?>[externalId],
    );
    if (rows.isEmpty) {
      return null;
    }
    return _mapWork(rows.first);
  }

  AsmrWorkRecord? findByKey(String providerId, String externalId) {
    final rows = _manager.database.select(
      'SELECT * FROM asmr_works WHERE provider_id = ? AND external_id = ? LIMIT 1;',
      <Object?>[providerId, externalId],
    );
    if (rows.isEmpty) {
      return null;
    }
    return _mapWork(rows.first);
  }

  static AsmrWorkRecord _mapWork(Row row) => AsmrWorkRecord(
    externalId: row['external_id'] as String,
    providerId: row['provider_id'] as String,
    workCode: row['work_code'] as String?,
    title: row['title'] as String,
    circle: row['circle'] as String?,
    voiceActors: _decodeStringList(row['voice_actors_json'] as String),
    tags: _decodeStringList(row['tags_json'] as String),
    isAdult: (row['is_adult'] as int) != 0,
    relativePath: row['relative_path'] as String,
    trackCount: row['track_count'] as int,
    hasScripts: (row['has_scripts'] as int) != 0,
    hasExtras: (row['has_extras'] as int) != 0,
    extrasCount: row['extras_count'] as int,
    jellyfinItemId: row['jellyfin_item_id'] as String?,
    updatedAt: row['updated_at'] as String,
  );
}

String _utcNowIso() => DateTime.now().toUtc().toIso8601String();

bool _sameStringList(List<String> left, List<String> right) {
  if (left.length != right.length) {
    return false;
  }
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) {
      return false;
    }
  }
  return true;
}

List<String> _decodeStringList(String raw) {
  final decoded = jsonDecode(raw);
  if (decoded is! List) {
    return const <String>[];
  }
  return decoded.whereType<String>().toList(growable: false);
}

Map<String, Object?> _decodeObjectMap(String raw) {
  final decoded = jsonDecode(raw);
  if (decoded is! Map) {
    return const <String, Object?>{};
  }
  return <String, Object?>{
    for (final entry in decoded.entries)
      if (entry.key is String) entry.key as String: entry.value,
  };
}
