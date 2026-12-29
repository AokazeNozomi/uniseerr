import '../errors/domain_errors.dart';
import 'sqlite_helpers.dart';

/// Repository for non-secret application key-value settings stored in
/// `app_settings (key, value, updated_at)`.
final class SettingsRepository {
  const SettingsRepository(this._manager, {this._clock});

  final SqliteDatabaseManager _manager;
  final DateTime Function()? _clock;

  DateTime _now(DateTime? override) => override ?? (_clock ?? DateTime.now)();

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

  /// Upserts a single setting key.
  void set(String key, String value, {DateTime? now}) {
    applyChanges(<String, String?>{key: value}, now: now);
  }

  /// Deletes a single setting key.
  void delete(String key) {
    final trimmed = _requireSettingKey(key);
    _manager.database.execute(
      'DELETE FROM app_settings WHERE key = ?;',
      <Object?>[trimmed],
    );
  }

  /// Atomically upserts all [values] inside one `IMMEDIATE` transaction.
  void setMany(Map<String, String> values, {DateTime? now}) {
    applyChanges(values, now: now);
  }

  /// Atomically upserts non-null entries and deletes null entries inside one
  /// `IMMEDIATE` transaction.
  void applyChanges(Map<String, String?> changes, {DateTime? now}) {
    if (changes.isEmpty) {
      return;
    }
    final timestamp = formatSqliteUtcTimestamp(_now(now));
    _manager.runInImmediateTransaction((database) {
      for (final entry in changes.entries) {
        final key = _requireSettingKey(entry.key);
        final value = entry.value;
        if (value == null) {
          database.execute('DELETE FROM app_settings WHERE key = ?;', <Object?>[
            key,
          ]);
        } else {
          database.execute(
            'INSERT INTO app_settings (key, value, updated_at) VALUES (?, ?, ?) '
            'ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at;',
            <Object?>[key, value, timestamp],
          );
        }
      }
    });
  }

  static String _requireSettingKey(String rawKey) {
    final trimmed = rawKey.trim();
    if (trimmed.isEmpty) {
      throw const ValidationError('Setting key must not be empty.');
    }
    return trimmed;
  }
}
