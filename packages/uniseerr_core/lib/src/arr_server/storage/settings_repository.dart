import '../../storage/sqlite_helpers.dart';

/// Repository for non-secret application key-value settings stored in
/// `app_settings`.
final class SettingsRepository {
  const SettingsRepository(this._manager);

  final SqliteDatabaseManager _manager;

  Map<String, String> getAll() {
    final rows = _manager.database.select(
      'SELECT key, value FROM app_settings ORDER BY key ASC;',
    );
    return <String, String>{
      for (final row in rows) row['key'] as String: row['value'] as String,
    };
  }

  String? get(String key) {
    final rows = _manager.database.select(
      'SELECT value FROM app_settings WHERE key = ? LIMIT 1;',
      <Object?>[key],
    );
    if (rows.isEmpty) {
      return null;
    }
    return rows.first['value'] as String;
  }

  /// Parses a boolean setting (`true`/`false`/`1`/`0`/`yes`/`no`), falling back
  /// to [defaultValue] when unset or unrecognized.
  bool getBool(String key, {required bool defaultValue}) {
    final raw = get(key)?.trim().toLowerCase();
    if (raw == null || raw.isEmpty) {
      return defaultValue;
    }
    if (raw == 'true' || raw == '1' || raw == 'yes') {
      return true;
    }
    if (raw == 'false' || raw == '0' || raw == 'no') {
      return false;
    }
    return defaultValue;
  }

  void setMany(Map<String, String> values) {
    final now = formatSqliteUtcTimestamp(DateTime.now());
    _manager.runInImmediateTransaction((database) {
      for (final entry in values.entries) {
        database.execute(
          'INSERT INTO app_settings (key, value, updated_at) VALUES (?, ?, ?) '
          'ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at;',
          <Object?>[entry.key, entry.value, now],
        );
      }
    });
  }
}
