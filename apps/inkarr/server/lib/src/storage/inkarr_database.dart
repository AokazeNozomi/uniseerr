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
];

/// Cohesive persistence facade over `Inkarr.db` exposing typed repositories.
final class InkarrDatabase {
  InkarrDatabase._(this.manager)
    : auth = AuthRepository(manager),
      settings = SettingsRepository(manager),
      extensions = ExtensionRepositoryStore(manager),
      works = MangaWorkRepository(manager),
      requests = FulfillmentRequestRepository(manager),
      jobs = JobQueueRepository(manager);

  /// Opens (or creates) a persistent SQLite WAL database at [filePath] and runs
  /// pending migrations.
  factory InkarrDatabase.open(String filePath) {
    final manager = SqliteDatabaseManager.open(filePath);
    try {
      manager.migrate(inkarrMigrations);
      return InkarrDatabase._(manager);
    } catch (_) {
      manager.close();
      rethrow;
    }
  }

  /// Opens an isolated in-memory SQLite database and runs pending migrations.
  factory InkarrDatabase.inMemory() {
    final manager = SqliteDatabaseManager.inMemory();
    try {
      manager.migrate(inkarrMigrations);
      return InkarrDatabase._(manager);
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
  const ExtensionRepositoryStore(this._manager);

  final SqliteDatabaseManager _manager;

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
      '  last_synced_at = excluded.last_synced_at;',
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

  /// Inserts or updates a catalog extension record while enforcing TrustGate:
  /// - Rejects cross-repository hijacking of an existing extension `id`.
  /// - New extensions always start in [ExtensionStatus.pendingApproval].
  /// - Previously approved extensions whose `sha256`, `downloadUrl`,
  ///   `ecosystem`, or `apiFamily` changes transition to
  ///   [ExtensionStatus.digestChanged] and clear `artifact_path` until an
  ///   administrator explicitly re-installs and re-approves.
  InstalledExtension upsertDiscoveredExtension({
    required String id,
    required String repoId,
    required ExtensionEcosystem ecosystem,
    required String name,
    required String version,
    required String downloadUrl,
    required String sha256,
    required List<String> languages,
    required String contentRating,
    String? apiFamily,
  }) {
    final normalizedDigest = sha256.trim().toLowerCase();
    final now = _utcNowIso();
    return _manager.runInImmediateTransaction(
      (database) => _upsertDiscoveredExtensionInTransaction(
        database,
        repoId: repoId,
        id: id,
        ecosystem: ecosystem,
        name: name,
        version: version,
        downloadUrl: downloadUrl,
        normalizedDigest: normalizedDigest,
        languages: languages,
        contentRating: contentRating,
        apiFamily: apiFamily,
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
      for (final entry in entries) {
        results.add(
          _upsertDiscoveredExtensionInTransaction(
            database,
            repoId: repoId,
            id: entry.id,
            ecosystem: entry.ecosystem,
            name: entry.name,
            version: entry.version,
            downloadUrl: entry.downloadUrl,
            normalizedDigest: entry.sha256.trim().toLowerCase(),
            languages: entry.languages,
            contentRating: entry.contentRating,
            apiFamily: entry.apiFamily,
            now: now,
          ),
        );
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
    required String id,
    required ExtensionEcosystem ecosystem,
    required String name,
    required String version,
    required String downloadUrl,
    required String normalizedDigest,
    required List<String> languages,
    required String contentRating,
    String? apiFamily,
    required String now,
  }) {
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
        '  api_family, settings_json, artifact_path, updated_at'
        ') VALUES (?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, NULL, ?);',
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
        '  api_family = ?, artifact_path = ?, updated_at = ? '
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
  void setInstalledArtifact({
    required String id,
    required String artifactPath,
    String? sha256,
  }) {
    final normalizedDigest = sha256?.trim().toLowerCase();
    if (normalizedDigest != null && normalizedDigest.isNotEmpty) {
      _manager.database.execute(
        'UPDATE installed_extensions SET artifact_path = ?, sha256 = ?, '
        'updated_at = ? WHERE id = ?;',
        <Object?>[artifactPath, normalizedDigest, _utcNowIso(), id],
      );
    } else {
      _manager.database.execute(
        'UPDATE installed_extensions SET artifact_path = ?, updated_at = ? '
        'WHERE id = ?;',
        <Object?>[artifactPath, _utcNowIso(), id],
      );
    }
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
      '  komga_series_id, hydrated_source, hydrated_external_id, updated_at'
      ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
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
        work.updatedAt,
      ],
    );
  }

  List<MangaWorkRecord> list({int limit = 50, int offset = 0}) {
    final rows = _manager.database.select(
      'SELECT * FROM manga_works ORDER BY updated_at DESC LIMIT ? OFFSET ?;',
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
    updatedAt: row['updated_at'] as String,
  );
}

String _utcNowIso() => formatSqliteUtcTimestamp(DateTime.now());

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
  return <String, Object?>{
    for (final entry in decoded.entries)
      if (entry.key is String) entry.key as String: entry.value,
  };
}
