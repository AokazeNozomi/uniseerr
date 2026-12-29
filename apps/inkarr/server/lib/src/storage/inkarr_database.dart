import 'dart:convert';

import 'package:meta/meta.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/inkarr_models.dart';

/// Validated catalog extension record staged for transactional repository sync.
@immutable
final class DiscoveredExtensionInput {
  const DiscoveredExtensionInput({
    required this.id,
    required this.ecosystem,
    required this.name,
    required this.version,
    required this.downloadUrl,
    required this.sha256,
    required this.languages,
    required this.contentRating,
    this.apiFamily,
    this.allowedHosts = const <String>[],
  });

  final String id;
  final ExtensionEcosystem ecosystem;
  final String name;
  final String version;
  final String downloadUrl;
  final String sha256;
  final List<String> languages;
  final String contentRating;
  final String? apiFamily;
  final List<String> allowedHosts;
}

/// Versioned SQLite migrations for `Inkarr.db`.
final List<DatabaseMigration> inkarrMigrations = <DatabaseMigration>[
  DatabaseMigration(
    version: 1,
    description: 'Initial Inkarr schema',
    up: (Database database) {
      createArrCoreTables(database);
      database
        ..execute('''
          CREATE TABLE extension_repos (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            ecosystem TEXT NOT NULL,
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
            ecosystem TEXT NOT NULL,
            name TEXT NOT NULL,
            version TEXT NOT NULL,
            download_url TEXT NOT NULL,
            sha256 TEXT NOT NULL,
            approved_sha256 TEXT,
            status TEXT NOT NULL,
            languages_json TEXT NOT NULL,
            content_rating TEXT NOT NULL,
            api_family TEXT,
            settings_json TEXT NOT NULL,
            artifact_path TEXT,
            updated_at TEXT NOT NULL
          );
        ''')
        ..execute('''
          CREATE TABLE manga_works (
            external_id TEXT NOT NULL,
            provider_id TEXT NOT NULL,
            canonical_ids_json TEXT NOT NULL,
            title TEXT NOT NULL,
            subtitle TEXT,
            authors_json TEXT NOT NULL,
            artists_json TEXT NOT NULL,
            tags_json TEXT NOT NULL,
            language TEXT,
            is_adult INTEGER NOT NULL DEFAULT 0,
            relative_path TEXT NOT NULL,
            page_count INTEGER NOT NULL DEFAULT 0,
            chapter_count INTEGER NOT NULL DEFAULT 0,
            komga_book_id TEXT,
            komga_series_id TEXT,
            hydrated_source TEXT,
            hydrated_external_id TEXT,
            updated_at TEXT NOT NULL,
            PRIMARY KEY (provider_id, external_id)
          );
        ''')
        ..execute(
          'CREATE INDEX idx_manga_works_external_id '
          'ON manga_works (external_id);',
        );
    },
  ),
  DatabaseMigration(
    version: 2,
    description: 'Add index on manga_works.relative_path',
    up: (Database database) {
      database.execute(
        'CREATE INDEX IF NOT EXISTS idx_manga_works_relative_path '
        'ON manga_works (relative_path);',
      );
    },
  ),
  DatabaseMigration(
    version: 3,
    description: 'Add cover_ref column to manga_works',
    up: (Database database) {
      database.execute('ALTER TABLE manga_works ADD COLUMN cover_ref TEXT;');
    },
  ),
  DatabaseMigration(
    version: 4,
    description: 'Add allowed_hosts_json column to installed_extensions',
    up: (Database database) {
      database.execute(
        'ALTER TABLE installed_extensions '
        "ADD COLUMN allowed_hosts_json TEXT NOT NULL DEFAULT '[]';",
      );
    },
  ),
  DatabaseMigration(
    version: 5,
    description: 'Add ongoing chapter monitoring columns to manga_works and translate_requested to fulfillment_requests',
    up: (Database database) {
      database
        ..execute(
          'ALTER TABLE manga_works '
          'ADD COLUMN monitored INTEGER NOT NULL DEFAULT 0 CHECK (monitored IN (0, 1));',
        )
        ..execute('ALTER TABLE manga_works ADD COLUMN series_status TEXT;')
        ..execute(
          'ALTER TABLE manga_works ADD COLUMN last_chapter_check_at TEXT;',
        )
        ..execute(
          'ALTER TABLE manga_works ADD COLUMN next_chapter_check_at TEXT;',
        )
        ..execute(
          'ALTER TABLE manga_works '
          'ADD COLUMN consecutive_no_update_checks INTEGER NOT NULL DEFAULT 0;',
        )
        ..execute(
          'ALTER TABLE manga_works '
          "ADD COLUMN downloaded_chapters_json TEXT NOT NULL DEFAULT '[]';",
        )
        ..execute(
          'ALTER TABLE fulfillment_requests '
          'ADD COLUMN translate_requested INTEGER NOT NULL DEFAULT 0 CHECK (translate_requested IN (0, 1));',
        );
    },
  ),
];

/// Cohesive persistence facade over `Inkarr.db` exposing typed repositories.
final class InkarrDatabase {
  InkarrDatabase._(this.manager, {DateTime Function()? clock})
    : auth = AuthRepository(manager),
      settings = SettingsRepository(manager),
      extensions = ExtensionRepositoryStore(manager, clock: clock),
      works = MangaWorkRepository(manager),
      requests = FulfillmentRequestRepository(manager),
      jobs = JobQueueRepository(manager);

  /// Opens (or creates) a persistent SQLite WAL database at [filePath] and runs
  /// pending migrations.
  factory InkarrDatabase.open(String filePath, {DateTime Function()? clock}) {
    final manager = SqliteDatabaseManager.open(filePath);
    try {
      manager.migrate(inkarrMigrations);
      return InkarrDatabase._(manager, clock: clock);
    } catch (_) {
      manager.close();
      rethrow;
    }
  }

  /// Opens an isolated in-memory SQLite database and runs pending migrations.
  factory InkarrDatabase.inMemory({DateTime Function()? clock}) {
    final manager = SqliteDatabaseManager.inMemory();
    try {
      manager.migrate(inkarrMigrations);
      return InkarrDatabase._(manager, clock: clock);
    } catch (_) {
      manager.close();
      rethrow;
    }
  }

  final SqliteDatabaseManager manager;
  final AuthRepository auth;
  final SettingsRepository settings;
  final ExtensionRepositoryStore extensions;
  final MangaWorkRepository works;
  final FulfillmentRequestRepository requests;
  final JobQueueRepository jobs;

  void close() => manager.close();
}

/// Repository for `extension_repos` and `installed_extensions` (TrustGate).
final class ExtensionRepositoryStore {
  const ExtensionRepositoryStore(this._manager, {this.clock});

  final SqliteDatabaseManager _manager;
  final DateTime Function()? clock;

  String _utcNowIso() => formatSqliteUtcTimestamp((clock ?? DateTime.now)());

  List<ExtensionRepository> listRepositories() {
    final rows = _manager.database.select(
      'SELECT id, name, ecosystem, index_url, enabled, last_synced_at, created_at '
      'FROM extension_repos ORDER BY name ASC;',
    );
    return rows.map(_mapRepository).toList(growable: false);
  }

  ExtensionRepository? getRepository(String id) {
    final rows = _manager.database.select(
      'SELECT id, name, ecosystem, index_url, enabled, last_synced_at, created_at '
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
      'INSERT INTO extension_repos ('
      '  id, name, ecosystem, index_url, enabled, last_synced_at, created_at'
      ') VALUES (?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET '
      '  name = excluded.name, ecosystem = excluded.ecosystem, '
      '  index_url = excluded.index_url, enabled = excluded.enabled, '
      '  last_synced_at = COALESCE(excluded.last_synced_at, extension_repos.last_synced_at);',
      <Object?>[
        repository.id,
        repository.name,
        repository.ecosystem.wireValue,
        repository.indexUrl,
        repository.enabled ? 1 : 0,
        repository.lastSyncedAt,
        repository.createdAt,
      ],
    );
  }

  List<InstalledExtension> deleteRepository(String id) {
    return _manager.runInImmediateTransaction((database) {
      final rows = database.select(
        'SELECT * FROM installed_extensions WHERE repo_id = ?;',
        <Object?>[id],
      );
      final deleted = rows.map(_mapExtension).toList(growable: false);
      database
        ..execute(
          'DELETE FROM installed_extensions WHERE repo_id = ?;',
          <Object?>[id],
        )
        ..execute('DELETE FROM extension_repos WHERE id = ?;', <Object?>[id]);
      return deleted;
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

  /// Inserts or updates a catalog extension record while enforcing TrustGate:
  /// - Rejects cross-repository hijacking of an existing extension `id`.
  /// - New extensions always start in [ExtensionStatus.pendingApproval].
  /// - Previously approved extensions whose `sha256`, `downloadUrl`,
  ///   `ecosystem`, `apiFamily`, or canonical `allowedHosts` changes transition
  ///   to [ExtensionStatus.digestChanged] and clear `artifact_path` until an
  ///   administrator explicitly re-installs and re-approves.
  InstalledExtension upsertDiscoveredExtension({
    required String repoId,
    required DiscoveredExtensionInput entry,
  }) {
    final now = _utcNowIso();
    return _manager.runInImmediateTransaction(
      (database) => _upsertDiscoveredExtensionInTransaction(
        database,
        repoId: repoId,
        entry: entry,
        now: now,
      ).saved,
    );
  }

  /// Atomically checks cross-repository conflicts for all [entries], upserts
  /// every entry, and updates `extension_repos.last_synced_at` in one
  /// `BEGIN IMMEDIATE` transaction.
  List<({InstalledExtension? prior, InstalledExtension saved})>
  syncRepositoryBatch({
    required String repoId,
    required List<DiscoveredExtensionInput> entries,
  }) {
    final now = _utcNowIso();
    return _manager.runInImmediateTransaction((database) {
      final repoRows = database.select(
        'SELECT 1 FROM extension_repos WHERE id = ? LIMIT 1;',
        <Object?>[repoId],
      );
      if (repoRows.isEmpty) {
        throw NotFoundError('Extension repository "$repoId" was not found.');
      }
      for (final entry in entries) {
        final existingRows = database.select(
          'SELECT repo_id FROM installed_extensions WHERE id = ? LIMIT 1;',
          <Object?>[entry.id],
        );
        if (existingRows.isNotEmpty) {
          final existingRepoId = existingRows.first['repo_id'] as String;
          if (existingRepoId != repoId) {
            throw ConflictError(
              'Extension "${entry.id}" is already owned by repository '
              '"$existingRepoId" and cannot be overwritten by "$repoId".',
            );
          }
        }
      }
      final results =
          <({InstalledExtension? prior, InstalledExtension saved})>[];
      final syncedIds = <String>{};
      for (final entry in entries) {
        syncedIds.add(entry.id);
        results.add(
          _upsertDiscoveredExtensionInTransaction(
            database,
            repoId: repoId,
            entry: entry,
            now: now,
          ),
        );
      }
      final staleRows = database.select(
        'SELECT id FROM installed_extensions '
        "WHERE repo_id = ? AND artifact_path IS NULL AND approved_sha256 IS NULL AND status = 'pending_approval';",
        <Object?>[repoId],
      );
      for (final row in staleRows) {
        final staleId = row['id'] as String;
        if (!syncedIds.contains(staleId)) {
          database.execute(
            'DELETE FROM installed_extensions WHERE id = ? AND repo_id = ?;',
            <Object?>[staleId, repoId],
          );
        }
      }
      database.execute(
        'UPDATE extension_repos SET last_synced_at = ? WHERE id = ?;',
        <Object?>[now, repoId],
      );
      return results;
    });
  }

  ({InstalledExtension? prior, InstalledExtension saved})
  _upsertDiscoveredExtensionInTransaction(
    Database database, {
    required String repoId,
    required DiscoveredExtensionInput entry,
    required String now,
  }) {
    final id = entry.id;
    final ecosystem = entry.ecosystem;
    final name = entry.name;
    final version = entry.version;
    final downloadUrl = entry.downloadUrl;
    final normalizedDigest = entry.sha256.trim().toLowerCase();
    final languages = entry.languages;
    final contentRating = entry.contentRating;
    final apiFamily = entry.apiFamily;
    final normalizedAllowedHosts = entry.allowedHosts.isEmpty
        ? const <String>[]
        : canonicalizeAllowedHosts(entry.allowedHosts);
    final existingRows = database.select(
      'SELECT * FROM installed_extensions WHERE id = ? LIMIT 1;',
      <Object?>[id],
    );
    final InstalledExtension? prior;
    if (existingRows.isEmpty) {
      prior = null;
      database.execute(
        'INSERT INTO installed_extensions ('
        '  id, repo_id, ecosystem, name, version, download_url, sha256, '
        '  approved_sha256, status, languages_json, content_rating, '
        '  api_family, allowed_hosts_json, settings_json, artifact_path, '
        '  updated_at'
        ') VALUES (?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, NULL, ?);',
        <Object?>[
          id,
          repoId,
          ecosystem.wireValue,
          name,
          version,
          downloadUrl,
          normalizedDigest,
          ExtensionStatus.pendingApproval.wireValue,
          jsonEncode(languages),
          contentRating,
          apiFamily,
          jsonEncode(normalizedAllowedHosts),
          '{}',
          now,
        ],
      );
    } else {
      final existing = _mapExtension(existingRows.first);
      prior = existing;
      if (existing.repoId != repoId) {
        throw ConflictError(
          'Extension "$id" is already owned by repository "${existing.repoId}" '
          'and cannot be overwritten by "$repoId".',
        );
      }
      final existingAllowedHosts = _canonicalizeExistingAllowedHosts(
        existing.allowedHosts,
      );
      final allowedHostsChanged = !_sameStringList(
        existingAllowedHosts,
        normalizedAllowedHosts,
      );
      final incomingDigestChanged =
          normalizedDigest.isNotEmpty &&
          (existing.sha256 != normalizedDigest ||
              (existing.approvedSha256 != null &&
                  existing.approvedSha256 != normalizedDigest));
      final versionChangedWithoutDigest =
          normalizedDigest.isEmpty && existing.version != version;
      final trustChanged =
          incomingDigestChanged ||
          versionChangedWithoutDigest ||
          allowedHostsChanged ||
          existing.ecosystem != ecosystem ||
          existing.downloadUrl != downloadUrl ||
          (apiFamily != null &&
              existing.apiFamily != null &&
              existing.apiFamily != apiFamily);
      final nextDigest = (trustChanged && normalizedDigest.isEmpty)
          ? ''
          : (normalizedDigest.isNotEmpty ? normalizedDigest : existing.sha256);
      final nextStatus = trustChanged
          ? ((existing.status == ExtensionStatus.approved ||
                    existing.approvedSha256 != null)
                ? ExtensionStatus.digestChanged
                : ExtensionStatus.pendingApproval)
          : existing.status;
      final nextArtifactPath = trustChanged ? null : existing.artifactPath;
      database.execute(
        'UPDATE installed_extensions SET '
        '  repo_id = ?, ecosystem = ?, name = ?, version = ?, download_url = ?, '
        '  sha256 = ?, status = ?, languages_json = ?, content_rating = ?, '
        '  api_family = ?, allowed_hosts_json = ?, artifact_path = ?, '
        '  updated_at = ? '
        'WHERE id = ?;',
        <Object?>[
          repoId,
          ecosystem.wireValue,
          name,
          version,
          downloadUrl,
          nextDigest,
          nextStatus.wireValue,
          jsonEncode(languages),
          contentRating,
          apiFamily ?? existing.apiFamily,
          jsonEncode(normalizedAllowedHosts),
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
    return (prior: prior, saved: _mapExtension(savedRows.first));
  }

  /// Stores the downloaded artifact path and computed SHA-256 digest (for
  /// repositories whose catalog index omitted a digest).
  ///
  /// When optional CAS preconditions ([expectedDownloadUrl], [expectedVersion],
  /// [expectedSha256], [expectedPolicy]) are supplied, throws [ConflictError]
  /// if the row no longer matches.
  void setInstalledArtifact({
    required String id,
    required String artifactPath,
    String? sha256,
    String? expectedDownloadUrl,
    String? expectedVersion,
    String? expectedSha256,
    InstalledExtension? expectedPolicy,
  }) {
    final normalizedDigest = sha256?.trim().toLowerCase();
    final setClauses = <String>[
      'artifact_path = ?',
      if (normalizedDigest != null && normalizedDigest.isNotEmpty) 'sha256 = ?',
      'updated_at = ?',
    ];
    final args = <Object?>[
      artifactPath,
      if (normalizedDigest != null && normalizedDigest.isNotEmpty)
        normalizedDigest,
      _utcNowIso(),
    ];
    final whereClauses = <String>['id = ?'];
    args.add(id);
    if (expectedDownloadUrl != null) {
      whereClauses.add('download_url = ?');
      args.add(expectedDownloadUrl);
    }
    if (expectedVersion != null) {
      whereClauses.add('version = ?');
      args.add(expectedVersion);
    }
    if (expectedSha256 != null) {
      whereClauses.add('sha256 = ?');
      args.add(expectedSha256.trim().toLowerCase());
    }
    if (expectedPolicy != null) {
      whereClauses
        ..add('ecosystem = ?')
        ..add('api_family IS ?');
      args
        ..add(expectedPolicy.ecosystem.wireValue)
        ..add(expectedPolicy.apiFamily);
    }
    _manager.database.execute(
      'UPDATE installed_extensions SET ${setClauses.join(', ')} '
      'WHERE ${whereClauses.join(' AND ')};',
      args,
    );
    if (_manager.database.updatedRows == 0) {
      throw ConflictError(
        'Extension "$id" changed while installing; retry after syncing.',
      );
    }
  }

  /// Marks [id] approved only when its persisted `sha256` (and optional
  /// [expectedArtifactPath] / [expectedPolicy]) still matches [verifiedSha256].
  void approveExtension(
    String id,
    String verifiedSha256, {
    String? expectedArtifactPath,
    InstalledExtension? expectedPolicy,
  }) {
    final normalizedSha = verifiedSha256.trim().toLowerCase();
    final whereClauses = <String>['id = ?', 'sha256 = ?'];
    final args = <Object?>[
      normalizedSha,
      ExtensionStatus.approved.wireValue,
      _utcNowIso(),
      id,
      normalizedSha,
    ];
    if (expectedArtifactPath != null) {
      whereClauses.add('artifact_path = ?');
      args.add(expectedArtifactPath);
    }
    if (expectedPolicy != null) {
      whereClauses
        ..add('ecosystem = ?')
        ..add('api_family IS ?');
      args
        ..add(expectedPolicy.ecosystem.wireValue)
        ..add(expectedPolicy.apiFamily);
    }
    _manager.database.execute(
      'UPDATE installed_extensions SET '
      '  approved_sha256 = ?, status = ?, updated_at = ? '
      'WHERE ${whereClauses.join(' AND ')};',
      args,
    );
    if (_manager.database.updatedRows == 0) {
      throw ConflictError(
        'Extension "$id" changed while approving; retry after reviewing the updated manifest.',
      );
    }
  }

  void setStatus(String id, ExtensionStatus status) {
    _manager.database.execute(
      'UPDATE installed_extensions SET status = ?, updated_at = ? WHERE id = ?;',
      <Object?>[status.wireValue, _utcNowIso(), id],
    );
  }

  void clearArtifactPath(String id) {
    _manager.database.execute(
      'UPDATE installed_extensions SET artifact_path = NULL, updated_at = ? '
      'WHERE id = ?;',
      <Object?>[_utcNowIso(), id],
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
    ecosystem: ExtensionEcosystem.fromWireValue(row['ecosystem'] as String),
    indexUrl: row['index_url'] as String,
    enabled: (row['enabled'] as int) != 0,
    lastSyncedAt: row['last_synced_at'] as String?,
    createdAt: row['created_at'] as String,
  );

  static InstalledExtension _mapExtension(Row row) => InstalledExtension(
    id: row['id'] as String,
    repoId: row['repo_id'] as String,
    ecosystem: ExtensionEcosystem.fromWireValue(row['ecosystem'] as String),
    name: row['name'] as String,
    version: row['version'] as String,
    downloadUrl: row['download_url'] as String,
    sha256: row['sha256'] as String,
    approvedSha256: row['approved_sha256'] as String?,
    status: ExtensionStatus.fromWireValue(row['status'] as String),
    languages: _decodeStringList(row['languages_json'] as String),
    contentRating: row['content_rating'] as String,
    apiFamily: row['api_family'] as String?,
    allowedHosts: _decodeStringList(row['allowed_hosts_json'] as String),
    settings: _decodeObjectMap(row['settings_json'] as String),
    artifactPath: row['artifact_path'] as String?,
    updatedAt: row['updated_at'] as String,
  );
}

/// Repository for `manga_works`.
final class MangaWorkRepository {
  const MangaWorkRepository(this._manager);

  final SqliteDatabaseManager _manager;

  void upsert(MangaWorkRecord work) {
    _manager.database.execute(
      'INSERT INTO manga_works ('
      '  external_id, provider_id, canonical_ids_json, title, subtitle, '
      '  authors_json, artists_json, tags_json, language, is_adult, '
      '  relative_path, page_count, chapter_count, komga_book_id, '
      '  komga_series_id, hydrated_source, hydrated_external_id, cover_ref, '
      '  monitored, series_status, last_chapter_check_at, '
      '  next_chapter_check_at, consecutive_no_update_checks, '
      '  downloaded_chapters_json, updated_at'
      ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(provider_id, external_id) DO UPDATE SET '
      '  canonical_ids_json = excluded.canonical_ids_json, '
      '  title = excluded.title, '
      '  subtitle = excluded.subtitle, '
      '  authors_json = excluded.authors_json, '
      '  artists_json = excluded.artists_json, '
      '  tags_json = excluded.tags_json, '
      '  language = excluded.language, '
      '  is_adult = excluded.is_adult, '
      '  relative_path = excluded.relative_path, '
      '  page_count = excluded.page_count, '
      '  chapter_count = excluded.chapter_count, '
      '  komga_book_id = COALESCE(excluded.komga_book_id, manga_works.komga_book_id), '
      '  komga_series_id = COALESCE(excluded.komga_series_id, manga_works.komga_series_id), '
      '  hydrated_source = COALESCE(excluded.hydrated_source, manga_works.hydrated_source), '
      '  hydrated_external_id = COALESCE(excluded.hydrated_external_id, manga_works.hydrated_external_id), '
      '  cover_ref = COALESCE(excluded.cover_ref, manga_works.cover_ref), '
      '  updated_at = excluded.updated_at;',
      <Object?>[
        work.externalId,
        work.providerId,
        jsonEncode(work.canonicalIds),
        work.title,
        work.subtitle,
        jsonEncode(work.authors),
        jsonEncode(work.artists),
        jsonEncode(work.tags),
        work.language,
        work.isAdult ? 1 : 0,
        work.relativePath,
        work.pageCount,
        work.chapterCount,
        work.komgaBookId,
        work.komgaSeriesId,
        work.hydratedSource,
        work.hydratedExternalId,
        work.coverRef,
        work.monitored ? 1 : 0,
        work.seriesStatus,
        work.lastChapterCheckAt,
        work.nextChapterCheckAt,
        work.consecutiveNoUpdateChecks,
        jsonEncode(work.downloadedChapterIds),
        work.updatedAt,
      ],
    );
  }

  /// Lists monitored works due for chapter checks ordered oldest-first (`NULL`
  /// `next_chapter_check_at` entries come first), optionally excluding
  /// [excludeProviderIds] before applying [limit].
  List<MangaWorkRecord> listDueMonitoredWorks({
    required String nowIso,
    int limit = 10,
    Set<String> excludeProviderIds = const <String>{},
  }) {
    final safeLimit = limit < 1 ? 1 : limit;
    final excluded = excludeProviderIds.toList(growable: false);
    final exclusionClause = excluded.isEmpty
        ? ''
        : '  AND provider_id NOT IN (${List<String>.filled(excluded.length, '?').join(', ')}) ';
    final rows = _manager.database.select(
      'SELECT * FROM manga_works '
      'WHERE monitored = 1 '
      '  AND (next_chapter_check_at IS NULL OR next_chapter_check_at <= ?) '
      '$exclusionClause'
      'ORDER BY next_chapter_check_at ASC '
      'LIMIT ?;',
      <Object?>[nowIso, ...excluded, safeLimit],
    );
    return rows.map(_mapWork).toList(growable: false);
  }

  /// Returns `true` if `(providerId, externalId)` already has an active
  /// fulfillment request (`queued`, `downloading`, `importing`, or
  /// `processing`).
  bool hasActiveRequestForWork({
    required String providerId,
    required String externalId,
  }) {
    final rows = _manager.database.select(
      'SELECT 1 FROM fulfillment_requests '
      'WHERE provider_id = ? AND external_id = ? '
      "  AND status IN ('queued', 'downloading', 'importing', 'processing') "
      'LIMIT 1;',
      <Object?>[providerId, externalId],
    );
    return rows.isNotEmpty;
  }

  /// Updates monitoring flag and next scheduled check timestamp for a work.
  MangaWorkRecord? updateMonitoringState({
    required String providerId,
    required String externalId,
    required bool monitored,
    required String? nextChapterCheckAt,
    String? seriesStatus,
    bool resetBackoff = false,
    String? updatedAt,
  }) {
    final setClauses = <String>[
      'monitored = ?',
      'next_chapter_check_at = ?',
      if (seriesStatus != null) 'series_status = ?',
      if (resetBackoff) 'consecutive_no_update_checks = 0',
      if (updatedAt != null) 'updated_at = ?',
    ];
    final args = <Object?>[
      monitored ? 1 : 0,
      nextChapterCheckAt,
      ?seriesStatus,
      ?updatedAt,
      providerId,
      externalId,
    ];
    _manager.database.execute(
      'UPDATE manga_works SET ${setClauses.join(', ')} '
      'WHERE provider_id = ? AND external_id = ?;',
      args,
    );
    return findByKey(providerId, externalId);
  }

  /// Persists the outcome and backoff schedule of a completed chapter check.
  MangaWorkRecord? recordChapterCheckResult({
    required String providerId,
    required String externalId,
    required String lastChapterCheckAt,
    required String? nextChapterCheckAt,
    required int consecutiveNoUpdateChecks,
    bool? monitored,
    String? seriesStatus,
  }) {
    final setClauses = <String>[
      'last_chapter_check_at = ?',
      'next_chapter_check_at = ?',
      'consecutive_no_update_checks = ?',
      if (monitored != null) 'monitored = ?',
      if (seriesStatus != null) 'series_status = ?',
    ];
    final args = <Object?>[
      lastChapterCheckAt,
      nextChapterCheckAt,
      consecutiveNoUpdateChecks,
      if (monitored != null) (monitored ? 1 : 0),
      ?seriesStatus,
      providerId,
      externalId,
    ];
    _manager.database.execute(
      'UPDATE manga_works SET ${setClauses.join(', ')} '
      'WHERE provider_id = ? AND external_id = ?;',
      args,
    );
    return findByKey(providerId, externalId);
  }

  /// Atomically merges [chapterKeys] into `downloaded_chapters_json` and
  /// optionally updates `series_status`.
  MangaWorkRecord? mergeDownloadedChapters({
    required String providerId,
    required String externalId,
    required Iterable<String> chapterKeys,
    String? seriesStatus,
    String? updatedAt,
  }) {
    return _manager.runInImmediateTransaction((database) {
      final rows = database.select(
        'SELECT downloaded_chapters_json FROM manga_works '
        'WHERE provider_id = ? AND external_id = ? LIMIT 1;',
        <Object?>[providerId, externalId],
      );
      if (rows.isEmpty) {
        return null;
      }
      final existing = _decodeStringList(
        rows.first['downloaded_chapters_json'] as String,
      );
      final merged = <String>{...existing};
      for (final rawKey in chapterKeys) {
        final trimmed = rawKey.trim();
        if (trimmed.isNotEmpty) {
          merged.add(trimmed);
        }
      }
      final setClauses = <String>[
        'downloaded_chapters_json = ?',
        if (seriesStatus != null) 'series_status = ?',
        if (updatedAt != null) 'updated_at = ?',
      ];
      final args = <Object?>[
        jsonEncode(merged.toList(growable: false)),
        ?seriesStatus,
        ?updatedAt,
        providerId,
        externalId,
      ];
      database.execute(
        'UPDATE manga_works SET ${setClauses.join(', ')} '
        'WHERE provider_id = ? AND external_id = ?;',
        args,
      );
      final updatedRows = database.select(
        'SELECT * FROM manga_works WHERE provider_id = ? AND external_id = ? LIMIT 1;',
        <Object?>[providerId, externalId],
      );
      return updatedRows.isEmpty ? null : _mapWork(updatedRows.first);
    });
  }

  List<MangaWorkRecord> list({int limit = 50, int offset = 0}) {
    final rows = _manager.database.select(
      'SELECT * FROM manga_works '
      'ORDER BY updated_at DESC, provider_id ASC, external_id ASC '
      'LIMIT ? OFFSET ?;',
      <Object?>[limit, offset],
    );
    return rows.map(_mapWork).toList(growable: false);
  }

  MangaWorkRecord? findByExternalId(String externalId) {
    final rows = _manager.database.select(
      'SELECT * FROM manga_works WHERE external_id = ? '
      'ORDER BY updated_at DESC, provider_id ASC LIMIT 1;',
      <Object?>[externalId],
    );
    if (rows.isEmpty) {
      return null;
    }
    return _mapWork(rows.first);
  }

  MangaWorkRecord? findByKey(String providerId, String externalId) {
    final rows = _manager.database.select(
      'SELECT * FROM manga_works WHERE provider_id = ? AND external_id = ? LIMIT 1;',
      <Object?>[providerId, externalId],
    );
    if (rows.isEmpty) {
      return null;
    }
    return _mapWork(rows.first);
  }

  MangaWorkRecord? findByRelativePath(String relativePath) {
    final rows = _manager.database.select(
      'SELECT * FROM manga_works WHERE relative_path = ? '
      'ORDER BY updated_at DESC, provider_id ASC LIMIT 1;',
      <Object?>[relativePath],
    );
    if (rows.isEmpty) {
      return null;
    }
    return _mapWork(rows.first);
  }

  static MangaWorkRecord _mapWork(Row row) => MangaWorkRecord(
    externalId: row['external_id'] as String,
    providerId: row['provider_id'] as String,
    canonicalIds: _decodeStringMap(row['canonical_ids_json'] as String),
    title: row['title'] as String,
    subtitle: row['subtitle'] as String?,
    authors: _decodeStringList(row['authors_json'] as String),
    artists: _decodeStringList(row['artists_json'] as String),
    tags: _decodeStringList(row['tags_json'] as String),
    language: row['language'] as String?,
    isAdult: (row['is_adult'] as int) != 0,
    relativePath: row['relative_path'] as String,
    pageCount: row['page_count'] as int,
    chapterCount: row['chapter_count'] as int,
    komgaBookId: row['komga_book_id'] as String?,
    komgaSeriesId: row['komga_series_id'] as String?,
    hydratedSource: row['hydrated_source'] as String?,
    hydratedExternalId: row['hydrated_external_id'] as String?,
    coverRef: row['cover_ref'] as String?,
    monitored: (row['monitored'] as int) != 0,
    seriesStatus: row['series_status'] as String?,
    lastChapterCheckAt: row['last_chapter_check_at'] as String?,
    nextChapterCheckAt: row['next_chapter_check_at'] as String?,
    consecutiveNoUpdateChecks: row['consecutive_no_update_checks'] as int,
    downloadedChapterIds: _decodeStringList(
      row['downloaded_chapters_json'] as String,
    ),
    updatedAt: row['updated_at'] as String,
  );
}

List<String> _canonicalizeExistingAllowedHosts(List<String> rawHosts) {
  if (rawHosts.isEmpty) {
    return const <String>[];
  }
  try {
    return canonicalizeAllowedHosts(rawHosts);
  } on ValidationError {
    final unique = <String>{};
    for (final rawHost in rawHosts) {
      var host = rawHost.trim().toLowerCase();
      if (!host.contains(':')) {
        while (host.endsWith('.')) {
          host = host.substring(0, host.length - 1);
        }
      }
      if (host.isEmpty) {
        continue;
      }
      unique.add(host);
    }
    final sorted = unique.toList(growable: false)..sort();
    return List<String>.unmodifiable(sorted);
  }
}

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

Map<String, String> _decodeStringMap(String raw) {
  final decoded = jsonDecode(raw);
  if (decoded is! Map) {
    return const <String, String>{};
  }
  return <String, String>{
    for (final entry in decoded.entries)
      if (entry.key is String && entry.value is String)
        entry.key as String: entry.value as String,
  };
}

Map<String, Object?> _decodeObjectMap(String raw) {
  final decoded = jsonDecode(raw);
  if (decoded is! Map) {
    return const <String, Object?>{};
  }
  return stringKeyMap(decoded);
}
