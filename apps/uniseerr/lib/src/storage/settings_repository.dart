import 'package:sqlite3/sqlite3.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'uniseerr_models.dart';

/// SQLite repository for key-value application settings.
final class SettingsRepository {
  SettingsRepository(this._manager);

  final SqliteDatabaseManager _manager;

  Database get _database => _manager.database;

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
}
