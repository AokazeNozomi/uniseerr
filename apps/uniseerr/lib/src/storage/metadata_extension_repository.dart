import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'metadata_extension_models.dart';
import 'uniseerr_models.dart';

export 'metadata_extension_models.dart';

/// SQLite repository managing metadata extension repositories, repo catalog
/// index entries, installed extensions, and built-in removal tombstones.
final class MetadataExtensionRepository {
  const MetadataExtensionRepository(this._manager);

  final SqliteDatabaseManager _manager;

  Database get _database => _manager.database;

  // ---------------------------------------------------------------------------
  // Repositories
  // ---------------------------------------------------------------------------

  List<MetadataExtensionRepoRecord> listRepos({bool allowAdult = true}) {
    final rows = allowAdult
        ? _database.select('''
            SELECT r.*, (
              SELECT COUNT(*) FROM metadata_repo_entries e WHERE e.repo_id = r.id
            ) AS entry_count
            FROM metadata_extension_repos r
            ORDER BY r.name COLLATE NOCASE ASC, r.id ASC;
            ''')
        : _database.select('''
            SELECT r.*, (
              SELECT COUNT(*) FROM metadata_repo_entries e
              WHERE e.repo_id = r.id AND e.content_rating != 'adult'
            ) AS entry_count
            FROM metadata_extension_repos r
            ORDER BY r.name COLLATE NOCASE ASC, r.id ASC;
            ''');
    return rows
        .map(
          (row) => MetadataExtensionRepoRecord.fromRow(
            row,
            entryCount: row['entry_count'] as int? ?? 0,
          ),
        )
        .toList(growable: false);
  }

  MetadataExtensionRepoRecord? getRepoById(
    String id, {
    bool allowAdult = true,
  }) {
    final rows = allowAdult
        ? _database.select(
            '''
            SELECT r.*, (
              SELECT COUNT(*) FROM metadata_repo_entries e WHERE e.repo_id = r.id
            ) AS entry_count
            FROM metadata_extension_repos r
            WHERE r.id = ?
            LIMIT 1;
            ''',
            <Object?>[id],
          )
        : _database.select(
            '''
            SELECT r.*, (
              SELECT COUNT(*) FROM metadata_repo_entries e
              WHERE e.repo_id = r.id AND e.content_rating != 'adult'
            ) AS entry_count
            FROM metadata_extension_repos r
            WHERE r.id = ?
            LIMIT 1;
            ''',
            <Object?>[id],
          );
    if (rows.isEmpty) {
      return null;
    }
    return MetadataExtensionRepoRecord.fromRow(
      rows.first,
      entryCount: rows.first['entry_count'] as int? ?? 0,
    );
  }

  MetadataExtensionRepoRecord createRepo({
    required String id,
    required String name,
    required String url,
    bool enabled = true,
    DateTime? now,
  }) {
    final timestamp = sqliteUtcNow(now);
    try {
      _database.execute(
        '''
        INSERT INTO metadata_extension_repos (
          id, name, url, enabled, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?);
        ''',
        <Object?>[
          id,
          requireNonEmptyText(name, 'name'),
          requireNonEmptyText(url, 'url'),
          enabled ? 1 : 0,
          timestamp,
          timestamp,
        ],
      );
    } on SqliteException catch (error) {
      if (error.extendedResultCode == 2067 || error.resultCode == 19) {
        throw ConflictError(
          'Metadata extension repository "$url" is already registered.',
        );
      }
      rethrow;
    }
    return getRepoById(id)!;
  }

  void updateRepoName(String repoId, String name, {DateTime? now}) {
    _database.execute(
      '''
      UPDATE metadata_extension_repos
      SET name = ?, updated_at = ?
      WHERE id = ?;
      ''',
      <Object?>[requireNonEmptyText(name, 'name'), sqliteUtcNow(now), repoId],
    );
  }

  void setRepoError(String repoId, String? error, {DateTime? now}) {
    _database.execute(
      '''
      UPDATE metadata_extension_repos
      SET last_error = ?, updated_at = ?
      WHERE id = ?;
      ''',
      <Object?>[normalizeOptionalText(error), sqliteUtcNow(now), repoId],
    );
  }

  bool deleteRepo(String repoId) {
    return _manager.runInImmediateTransaction((database) {
      database
        ..execute(
          'DELETE FROM metadata_repo_entries WHERE repo_id = ?;',
          <Object?>[repoId],
        )
        ..execute(
          'DELETE FROM metadata_extension_repos WHERE id = ?;',
          <Object?>[repoId],
        );
      return database.updatedRows > 0;
    });
  }

  // ---------------------------------------------------------------------------
  // Repository catalog entries (single-transaction atomic replacement)
  // ---------------------------------------------------------------------------

  /// Atomically replaces all indexed catalog entries for [repoId] inside a
  /// single `BEGIN IMMEDIATE` transaction and updates `last_synced_at`.
  void replaceRepoEntries({
    required String repoId,
    required List<MetadataRepoEntryRecord> entries,
    DateTime? now,
  }) {
    final timestamp = sqliteUtcNow(now);
    _manager.runInImmediateTransaction((database) {
      final exists = database.select(
        'SELECT 1 FROM metadata_extension_repos WHERE id = ? LIMIT 1;',
        <Object?>[repoId],
      );
      if (exists.isEmpty) {
        throw NotFoundError('Extension repository "$repoId" was not found.');
      }
      database.execute(
        'DELETE FROM metadata_repo_entries WHERE repo_id = ?;',
        <Object?>[repoId],
      );
      if (entries.isNotEmpty) {
        final statement = database.prepare('''
          INSERT INTO metadata_repo_entries (
            repo_id, extension_id, name, version, description, script_url,
            sha256, content_rating, languages_json, media_json, hosts_json,
            covers_json, manifest_json, updated_at
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
          ''');
        try {
          for (final entry in entries) {
            statement.execute(<Object?>[
              repoId,
              entry.extensionId,
              entry.name,
              entry.version,
              entry.description,
              entry.scriptUrl,
              entry.sha256.trim().toLowerCase(),
              entry.contentRating,
              jsonEncode(entry.languages),
              jsonEncode(entry.media),
              jsonEncode(entry.hosts),
              jsonEncode(entry.covers),
              jsonEncode(entry.manifest),
              timestamp,
            ]);
          }
        } finally {
          statement.dispose();
        }
      }
      database.execute(
        '''
        UPDATE metadata_extension_repos
        SET last_synced_at = ?, last_error = NULL, updated_at = ?
        WHERE id = ?;
        ''',
        <Object?>[timestamp, timestamp, repoId],
      );
    });
  }

  List<MetadataRepoEntryRecord> listRepoEntries({String? repoId}) {
    final rows = repoId == null
        ? _database.select('''
            SELECT * FROM metadata_repo_entries
            ORDER BY name COLLATE NOCASE ASC, repo_id ASC, extension_id ASC;
            ''')
        : _database.select(
            '''
            SELECT * FROM metadata_repo_entries
            WHERE repo_id = ?
            ORDER BY name COLLATE NOCASE ASC, extension_id ASC;
            ''',
            <Object?>[repoId],
          );
    return rows.map(MetadataRepoEntryRecord.fromRow).toList(growable: false);
  }

  List<MetadataRepoEntryRecord> findRepoEntriesByExtensionId(
    String extensionId, {
    String? repoId,
  }) {
    final rows = repoId == null
        ? _database.select(
            '''
            SELECT * FROM metadata_repo_entries
            WHERE extension_id = ?
            ORDER BY repo_id ASC;
            ''',
            <Object?>[extensionId],
          )
        : _database.select(
            '''
            SELECT * FROM metadata_repo_entries
            WHERE repo_id = ? AND extension_id = ?
            LIMIT 1;
            ''',
            <Object?>[repoId, extensionId],
          );
    return rows.map(MetadataRepoEntryRecord.fromRow).toList(growable: false);
  }

  // ---------------------------------------------------------------------------
  // Installed extensions
  // ---------------------------------------------------------------------------

  List<MetadataExtensionRecord> listInstalled() {
    final rows = _database.select('''
      SELECT * FROM metadata_extensions
      ORDER BY is_builtin DESC, name COLLATE NOCASE ASC, id ASC;
      ''');
    return rows.map(MetadataExtensionRecord.fromRow).toList(growable: false);
  }

  MetadataExtensionRecord? getInstalledById(String id) {
    final rows = _database.select(
      'SELECT * FROM metadata_extensions WHERE id = ? LIMIT 1;',
      <Object?>[id],
    );
    return rows.isEmpty ? null : MetadataExtensionRecord.fromRow(rows.first);
  }

  /// Inserts or replaces an installed metadata extension record.
  MetadataExtensionRecord upsertInstalled({
    required String id,
    required String name,
    required String version,
    String description = '',
    required Map<String, Object?> manifest,
    String? sourceRepoId,
    String? sourceUrl,
    String? scriptPath,
    required String expectedSha256,
    String? approvedSha256,
    DateTime? trustedAt,
    required bool isBuiltin,
    required bool enabled,
    required bool showInDiscover,
    Map<String, Object?> settings = const <String, Object?>{},
    required String contentRating,
    List<String> languages = const <String>[],
    List<String> media = const <String>[],
    List<String> hosts = const <String>[],
    List<String> covers = const <String>[],
    String? lastError,
    DateTime? now,
  }) {
    final timestamp = sqliteUtcNow(now);
    final trustedAtIso = trustedAt != null ? sqliteUtcNow(trustedAt) : null;
    return _manager.runInImmediateTransaction((database) {
      String? effectiveSourceRepoId = sourceRepoId;
      if (effectiveSourceRepoId != null) {
        final repoRows = database.select(
          'SELECT 1 FROM metadata_extension_repos WHERE id = ? LIMIT 1;',
          <Object?>[effectiveSourceRepoId],
        );
        if (repoRows.isEmpty) {
          effectiveSourceRepoId = null;
        }
      }
      database.execute(
        '''
        INSERT INTO metadata_extensions (
          id, name, version, description, manifest_json, source_repo_id,
          source_url, script_path, expected_sha256, approved_sha256, trusted_at,
          is_builtin, enabled, show_in_discover, settings_json, content_rating,
          languages_json, media_json, hosts_json, covers_json, last_error,
          installed_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
          name = excluded.name,
          version = excluded.version,
          description = excluded.description,
          manifest_json = excluded.manifest_json,
          source_repo_id = excluded.source_repo_id,
          source_url = excluded.source_url,
          script_path = excluded.script_path,
          expected_sha256 = excluded.expected_sha256,
          approved_sha256 = excluded.approved_sha256,
          trusted_at = excluded.trusted_at,
          is_builtin = excluded.is_builtin,
          enabled = excluded.enabled,
          show_in_discover = excluded.show_in_discover,
          settings_json = excluded.settings_json,
          content_rating = excluded.content_rating,
          languages_json = excluded.languages_json,
          media_json = excluded.media_json,
          hosts_json = excluded.hosts_json,
          covers_json = excluded.covers_json,
          last_error = excluded.last_error,
          updated_at = excluded.updated_at;
        ''',
        <Object?>[
          id,
          name,
          version,
          description,
          jsonEncode(manifest),
          effectiveSourceRepoId,
          sourceUrl,
          scriptPath,
          expectedSha256.trim().toLowerCase(),
          approvedSha256?.trim().toLowerCase(),
          trustedAtIso,
          isBuiltin ? 1 : 0,
          enabled ? 1 : 0,
          showInDiscover ? 1 : 0,
          jsonEncode(settings),
          contentRating,
          jsonEncode(languages),
          jsonEncode(media),
          jsonEncode(hosts),
          jsonEncode(covers),
          normalizeOptionalText(lastError),
          timestamp,
          timestamp,
        ],
      );
      final rows = database.select(
        'SELECT * FROM metadata_extensions WHERE id = ? LIMIT 1;',
        <Object?>[id],
      );
      return MetadataExtensionRecord.fromRow(rows.first);
    });
  }

  /// Inserts a built-in extension when absent and not tombstoned, or upgrades
  /// an existing built-in row in place when its bundled script SHA-256 changed
  /// (preserving user `settings_json`, `enabled`, and `show_in_discover`).
  bool insertOrUpgradeBuiltinIfNotTombstoned({
    required String id,
    required String name,
    required String version,
    String description = '',
    required Map<String, Object?> manifest,
    required String sha256,
    required bool enabled,
    required bool showInDiscover,
    required String contentRating,
    List<String> languages = const <String>[],
    List<String> media = const <String>[],
    List<String> hosts = const <String>[],
    List<String> covers = const <String>[],
    DateTime? now,
  }) {
    final timestamp = sqliteUtcNow(now);
    final normalizedSha = sha256.trim().toLowerCase();
    return _manager.runInImmediateTransaction((database) {
      final tombstoned = database.select(
        'SELECT 1 FROM metadata_builtin_tombstones WHERE id = ? LIMIT 1;',
        <Object?>[id],
      );
      if (tombstoned.isNotEmpty) {
        return false;
      }
      final existing = database.select(
        'SELECT is_builtin, expected_sha256, approved_sha256 '
        'FROM metadata_extensions WHERE id = ? LIMIT 1;',
        <Object?>[id],
      );
      if (existing.isNotEmpty) {
        final row = existing.first;
        if ((row['is_builtin'] as int? ?? 0) != 1) {
          return false;
        }
        final currentExpected = (row['expected_sha256'] as String? ?? '')
            .trim()
            .toLowerCase();
        final currentApproved = (row['approved_sha256'] as String? ?? '')
            .trim()
            .toLowerCase();
        if (currentExpected == normalizedSha &&
            currentApproved == normalizedSha) {
          return false;
        }
        database.execute(
          '''
          UPDATE metadata_extensions
          SET name = ?,
              version = ?,
              description = ?,
              manifest_json = ?,
              expected_sha256 = ?,
              approved_sha256 = ?,
              trusted_at = ?,
              content_rating = ?,
              languages_json = ?,
              media_json = ?,
              hosts_json = ?,
              covers_json = ?,
              last_error = NULL,
              updated_at = ?
          WHERE id = ? AND is_builtin = 1;
          ''',
          <Object?>[
            name,
            version,
            description,
            jsonEncode(manifest),
            normalizedSha,
            normalizedSha,
            timestamp,
            contentRating,
            jsonEncode(languages),
            jsonEncode(media),
            jsonEncode(hosts),
            jsonEncode(covers),
            timestamp,
            id,
          ],
        );
        return true;
      }
      database.execute(
        '''
        INSERT INTO metadata_extensions (
          id, name, version, description, manifest_json, source_repo_id,
          source_url, script_path, expected_sha256, approved_sha256, trusted_at,
          is_builtin, enabled, show_in_discover, settings_json, content_rating,
          languages_json, media_json, hosts_json, covers_json, last_error,
          installed_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, NULL, NULL, NULL, ?, ?, ?, 1, ?, ?, '{}', ?, ?, ?, ?, ?, NULL, ?, ?);
        ''',
        <Object?>[
          id,
          name,
          version,
          description,
          jsonEncode(manifest),
          normalizedSha,
          normalizedSha,
          timestamp,
          enabled ? 1 : 0,
          showInDiscover ? 1 : 0,
          contentRating,
          jsonEncode(languages),
          jsonEncode(media),
          jsonEncode(hosts),
          jsonEncode(covers),
          timestamp,
          timestamp,
        ],
      );
      return true;
    });
  }

  /// Marks [id] approved and enabled only when `expected_sha256` still matches
  /// [verifiedSha256].
  MetadataExtensionRecord approveExtension(
    String id,
    String verifiedSha256, {
    DateTime? now,
  }) {
    final timestamp = sqliteUtcNow(now);
    final normalizedSha = verifiedSha256.trim().toLowerCase();
    _database.execute(
      '''
      UPDATE metadata_extensions
      SET approved_sha256 = ?, trusted_at = ?, enabled = 1, last_error = NULL,
          updated_at = ?
      WHERE id = ? AND expected_sha256 = ?;
      ''',
      <Object?>[normalizedSha, timestamp, timestamp, id, normalizedSha],
    );
    if (_database.updatedRows == 0) {
      throw ConflictError(
        'Extension "$id" changed while approving; retry after reviewing its digest.',
      );
    }
    return getInstalledById(id)!;
  }

  /// Revokes approval, disables [id], and records [error] after integrity check
  /// failure.
  ///
  /// When [expectedSha256] or [matchApprovedSha256] is provided, only revokes
  /// if the row still matches that snapshot (avoiding clobbering a concurrent
  /// upgrade/re-approval). Returns `true` if a row was updated.
  bool revokeApprovalWithError(
    String id,
    String error, {
    String? expectedSha256,
    bool matchApprovedSha256 = false,
    String? approvedSha256,
    DateTime? now,
  }) {
    final whereClauses = <String>['id = ?'];
    final args = <Object?>[normalizeOptionalText(error), sqliteUtcNow(now), id];
    if (expectedSha256 != null) {
      whereClauses.add('expected_sha256 = ?');
      args.add(expectedSha256.trim().toLowerCase());
    }
    if (matchApprovedSha256) {
      whereClauses.add('approved_sha256 IS ?');
      args.add(approvedSha256?.trim().toLowerCase());
    }
    _database.execute('''
      UPDATE metadata_extensions
      SET approved_sha256 = NULL, trusted_at = NULL, enabled = 0,
          show_in_discover = 0, last_error = ?, updated_at = ?
      WHERE ${whereClauses.join(' AND ')};
      ''', args);
    return _database.updatedRows > 0;
  }

  MetadataExtensionRecord updateFlags(
    String id, {
    bool? enabled,
    bool? showInDiscover,
    bool? useProxy,
    bool clearUseProxy = false,
    String? expectedSha256,
    bool matchApprovedSha256 = false,
    String? approvedSha256,
    DateTime? now,
  }) => _manager.runInImmediateTransaction((database) {
    if (clearUseProxy && useProxy != null) {
      throw ArgumentError('Cannot specify both useProxy and clearUseProxy.');
    }
    final rows = database.select(
      'SELECT * FROM metadata_extensions WHERE id = ? LIMIT 1;',
      <Object?>[id],
    );
    if (rows.isEmpty) {
      throw NotFoundError('Metadata extension "$id" was not found.');
    }
    final existing = MetadataExtensionRecord.fromRow(rows.first);
    final enablingOrPinning = enabled == true || showInDiscover == true;
    if (enablingOrPinning && !existing.isApproved) {
      throw ForbiddenError(
        'Extension "$id" must pass Trust Gate approval before enabling or showing in Discover.',
      );
    }
    final int? nextUseProxy = clearUseProxy
        ? null
        : (useProxy != null
              ? (useProxy ? 1 : 0)
              : (existing.useProxy == null
                    ? null
                    : (existing.useProxy! ? 1 : 0)));
    final whereClauses = <String>['id = ?'];
    final args = <Object?>[
      (enabled ?? existing.enabled) ? 1 : 0,
      (showInDiscover ?? existing.showInDiscover) ? 1 : 0,
      nextUseProxy,
      sqliteUtcNow(now),
      id,
    ];
    if (expectedSha256 != null) {
      whereClauses.add('expected_sha256 = ?');
      args.add(expectedSha256.trim().toLowerCase());
    }
    if (matchApprovedSha256) {
      whereClauses.add('approved_sha256 IS ?');
      args.add(approvedSha256?.trim().toLowerCase());
    }
    if (enablingOrPinning) {
      whereClauses.add(
        'approved_sha256 IS NOT NULL AND approved_sha256 = expected_sha256',
      );
    }
    database.execute('''
      UPDATE metadata_extensions
      SET enabled = ?, show_in_discover = ?, use_proxy = ?, updated_at = ?
      WHERE ${whereClauses.join(' AND ')};
      ''', args);
    if (database.updatedRows == 0) {
      throw ConflictError(
        'Extension "$id" changed while updating flags; retry after reviewing its status.',
      );
    }
    final updatedRows = database.select(
      'SELECT * FROM metadata_extensions WHERE id = ? LIMIT 1;',
      <Object?>[id],
    );
    return MetadataExtensionRecord.fromRow(updatedRows.first);
  });

  MetadataExtensionRecord updateSettings(
    String id,
    Map<String, Object?> settings, {
    DateTime? now,
  }) {
    _database.execute(
      '''
      UPDATE metadata_extensions
      SET settings_json = ?, updated_at = ?
      WHERE id = ?;
      ''',
      <Object?>[jsonEncode(settings), sqliteUtcNow(now), id],
    );
    if (_database.updatedRows == 0) {
      throw NotFoundError('Metadata extension "$id" was not found.');
    }
    return getInstalledById(id)!;
  }

  void setExtensionError(
    String id,
    String? error, {
    String? expectedSha256,
    bool matchApprovedSha256 = false,
    String? approvedSha256,
    DateTime? now,
  }) {
    final whereClauses = <String>['id = ?'];
    final args = <Object?>[normalizeOptionalText(error), sqliteUtcNow(now), id];
    if (expectedSha256 != null) {
      whereClauses.add('expected_sha256 = ?');
      args.add(expectedSha256.trim().toLowerCase());
    }
    if (matchApprovedSha256) {
      whereClauses.add('approved_sha256 IS ?');
      args.add(approvedSha256?.trim().toLowerCase());
    }
    _database.execute('''
      UPDATE metadata_extensions
      SET last_error = ?, updated_at = ?
      WHERE ${whereClauses.join(' AND ')};
      ''', args);
  }

  /// Deletes [id], recording a tombstone in `metadata_builtin_tombstones` when
  /// [recordTombstone] is `true`.
  bool deleteInstalled(
    String id, {
    required bool recordTombstone,
    DateTime? now,
  }) {
    final timestamp = sqliteUtcNow(now);
    return _manager.runInImmediateTransaction((database) {
      if (recordTombstone) {
        database.execute(
          '''
          INSERT INTO metadata_builtin_tombstones (id, removed_at)
          VALUES (?, ?)
          ON CONFLICT(id) DO UPDATE SET removed_at = excluded.removed_at;
          ''',
          <Object?>[id, timestamp],
        );
      }
      database.execute(
        'DELETE FROM metadata_extensions WHERE id = ?;',
        <Object?>[id],
      );
      return database.updatedRows > 0;
    });
  }

  // ---------------------------------------------------------------------------
  // Built-in tombstones
  // ---------------------------------------------------------------------------

  Set<String> listBuiltinTombstones() {
    final rows = _database.select(
      'SELECT id FROM metadata_builtin_tombstones ORDER BY id ASC;',
    );
    return <String>{for (final row in rows) row['id'] as String};
  }

  void clearBuiltinTombstones() {
    _database.execute('DELETE FROM metadata_builtin_tombstones;');
  }
}
