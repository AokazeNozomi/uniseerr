import 'package:uniseerr_core/uniseerr_core.dart';

/// Formats [timestamp] (or the current time) as a fixed-width UTC ISO-8601
/// string safe for SQLite lexicographic ordering and index comparisons.
String sqliteUtcNow([DateTime? timestamp]) =>
    formatSqliteUtcTimestamp(timestamp ?? DateTime.now());

/// Trims [value] and throws [ValidationError] if the result is empty.
String requireNonEmptyText(String value, String fieldName) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) {
    throw ValidationError('$fieldName must not be empty.');
  }
  return trimmed;
}

/// Trims [value] and returns `null` when absent or blank.
String? normalizeOptionalText(String? value) {
  if (value == null) {
    return null;
  }
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}
