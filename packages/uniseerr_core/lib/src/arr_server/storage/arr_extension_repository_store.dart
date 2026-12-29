import 'dart:convert';

import 'package:meta/meta.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../errors/domain_errors.dart';
import '../../fulfillment/json_readers.dart';
import '../../storage/sqlite_helpers.dart';
import '../storage/arr_records.dart';

/// Shared SQLite persistence operations over `extension_repos` and
/// `installed_extensions` for Inkarr and Phonarr TrustGate stores.
///
/// Subclasses supply row mapping and schema-specific insert/update/CAS logic
/// while delegating listing, deletion, status/path/settings updates, and
/// transactional batch synchronization here.
abstract base class ArrExtensionRepositoryStore<TRepo, TExt> {
  const ArrExtensionRepositoryStore(this.manager, {this.clock});

  final SqliteDatabaseManager manager;
  final DateTime Function()? clock;

  /// Returns a fixed-width UTC timestamp string from [clock] (or `DateTime.now`).
  @protected
  String utcNowIso() => formatSqliteUtcTimestamp((clock ?? DateTime.now)());

  /// Maps a SQLite `extension_repos` row into [TRepo].
  @protected
  TRepo mapRepositoryRow(Row row);

  /// Maps a SQLite `installed_extensions` row into [TExt].
  @protected
  TExt mapExtensionRow(Row row);

  /// Columns selected from `extension_repos`.
  @protected
  String get repositorySelectColumns =>
      'id, name, index_url, enabled, last_synced_at, created_at';

  /// Lists all registered repositories sorted by name.
  List<TRepo> listRepositories() {
    final rows = manager.database.select(
      'SELECT $repositorySelectColumns FROM extension_repos ORDER BY name ASC;',
    );
    return rows.map(mapRepositoryRow).toList(growable: false);
  }

  /// Looks up a repository by [id], or returns `null` when absent.
  TRepo? getRepository(String id) {
    final rows = manager.database.select(
      'SELECT $repositorySelectColumns FROM extension_repos WHERE id = ? LIMIT 1;',
      <Object?>[id],
    );
    if (rows.isEmpty) {
      return null;
    }
    return mapRepositoryRow(rows.first);
  }

  /// Looks up a repository by normalized [indexUrl], or returns `null`.
  TRepo? getRepositoryByIndexUrl(String indexUrl) {
    final rows = manager.database.select(
      'SELECT $repositorySelectColumns FROM extension_repos WHERE index_url = ? LIMIT 1;',
      <Object?>[indexUrl],
    );
    if (rows.isEmpty) {
      return null;
    }
    return mapRepositoryRow(rows.first);
  }

  /// Updates a repository's display [name].
  void updateRepositoryName(String id, String name) {
    manager.database.execute(
      'UPDATE extension_repos SET name = ? WHERE id = ?;',
      <Object?>[name, id],
    );
  }

  /// Deletes repository [id] and all extensions it owns in a single `IMMEDIATE`
  /// transaction, throwing [NotFoundError] when absent and returning the
  /// deleted extension records for post-commit artifact cleanup.
  List<TExt> deleteRepository(String id) =>
      manager.runInImmediateTransaction((database) {
        final existingRepo = database.select(
          'SELECT id FROM extension_repos WHERE id = ? LIMIT 1;',
          <Object?>[id],
        );
        if (existingRepo.isEmpty) {
          throw NotFoundError('Extension repository "$id" was not found.');
        }
        final rows = database.select(
          'SELECT * FROM installed_extensions WHERE repo_id = ?;',
          <Object?>[id],
        );
        final deleted = rows.map(mapExtensionRow).toList(growable: false);
        database
          ..execute(
            'DELETE FROM installed_extensions WHERE repo_id = ?;',
            <Object?>[id],
          )
          ..execute('DELETE FROM extension_repos WHERE id = ?;', <Object?>[id]);
        return deleted;
      });

  /// Lists all extensions, optionally filtered by [status].
  List<TExt> listExtensions({ExtensionStatus? status}) {
    final rows = status == null
        ? manager.database.select(
            'SELECT * FROM installed_extensions ORDER BY name ASC;',
          )
        : manager.database.select(
            'SELECT * FROM installed_extensions WHERE status = ? ORDER BY name ASC;',
            <Object?>[status.wireValue],
          );
    return rows.map(mapExtensionRow).toList(growable: false);
  }

  /// Looks up an extension by [id], or returns `null` when absent.
  TExt? getExtension(String id) {
    final rows = manager.database.select(
      'SELECT * FROM installed_extensions WHERE id = ? LIMIT 1;',
      <Object?>[id],
    );
    if (rows.isEmpty) {
      return null;
    }
    return mapExtensionRow(rows.first);
  }

  /// Executes an atomic repository sync batch inside a single `IMMEDIATE`
  /// transaction: verifies [repoId] exists, checks cross-repository ownership
  /// conflicts, invokes [upsertEntry] for each entry, prunes unapproved stale
  /// `pending_approval` rows absent from [entryIds], and updates
  /// `last_synced_at`.
  @protected
  List<({TExt? prior, TExt saved})> runSyncRepositoryBatch<TEntry>({
    required String repoId,
    required List<TEntry> entries,
    required String Function(TEntry entry) idOf,
    required ({TExt? prior, TExt saved}) Function(
      Database database,
      TEntry entry,
      String now,
    )
    upsertEntry,
  }) {
    final now = utcNowIso();
    return manager.runInImmediateTransaction((database) {
      final repoRows = database.select(
        'SELECT 1 FROM extension_repos WHERE id = ? LIMIT 1;',
        <Object?>[repoId],
      );
      if (repoRows.isEmpty) {
        throw NotFoundError('Extension repository "$repoId" was not found.');
      }
      for (final entry in entries) {
        final entryId = idOf(entry);
        final existingRows = database.select(
          'SELECT repo_id FROM installed_extensions WHERE id = ? LIMIT 1;',
          <Object?>[entryId],
        );
        if (existingRows.isNotEmpty) {
          final existingRepoId = existingRows.first['repo_id'] as String;
          if (existingRepoId != repoId) {
            throw ConflictError(
              'Extension "$entryId" is already owned by repository '
              '"$existingRepoId" and cannot be overwritten by "$repoId".',
            );
          }
        }
      }
      final results = <({TExt? prior, TExt saved})>[];
      final syncedIds = <String>{};
      for (final entry in entries) {
        syncedIds.add(idOf(entry));
        results.add(upsertEntry(database, entry, now));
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

  /// Updates an extension's TrustGate [status].
  void setStatus(String id, ExtensionStatus status) {
    manager.database.execute(
      'UPDATE installed_extensions SET status = ?, updated_at = ? WHERE id = ?;',
      <Object?>[status.wireValue, utcNowIso(), id],
    );
  }

  /// Clears an extension's persisted `artifact_path`.
  void clearArtifactPath(String id) {
    manager.database.execute(
      'UPDATE installed_extensions SET artifact_path = NULL, updated_at = ? '
      'WHERE id = ?;',
      <Object?>[utcNowIso(), id],
    );
  }

  /// Persists JSON-encoded [settings] for extension [id].
  void updateSettings(String id, Map<String, Object?> settings) {
    manager.database.execute(
      'UPDATE installed_extensions SET settings_json = ?, updated_at = ? '
      'WHERE id = ?;',
      <Object?>[jsonEncode(settings), utcNowIso(), id],
    );
  }

  /// Compares two ordered string lists for element-wise equality.
  static bool sameStringList(List<String> left, List<String> right) {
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

  /// Decodes a JSON string array column safely into an ungrowable list.
  static List<String> decodeStringList(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! List) {
      return const <String>[];
    }
    return decoded.whereType<String>().toList(growable: false);
  }

  /// Decodes a JSON string-to-string object column safely.
  static Map<String, String> decodeStringMap(String raw) {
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

  /// Decodes a JSON object column into a string-keyed map safely.
  static Map<String, Object?> decodeObjectMap(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) {
      return const <String, Object?>{};
    }
    return stringKeyMap(decoded);
  }
}
