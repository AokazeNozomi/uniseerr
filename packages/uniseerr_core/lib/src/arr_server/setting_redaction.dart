/// Sentinel substituted in serialized API responses for non-empty secret-like
/// per-extension setting values.
const String redactedSettingSentinel = '[REDACTED]';

/// Returns `true` when [key] matches a credential, token, or cookie naming
/// pattern (`secret`, `password`, `apikey`, `api_key`, `token`, `cookie`).
bool isSecretLikeSettingKey(String key) {
  final lower = key.toLowerCase();
  return lower.contains('secret') ||
      lower.contains('password') ||
      lower.contains('apikey') ||
      lower.contains('api_key') ||
      lower.contains('token') ||
      lower.contains('cookie');
}

/// Replaces non-empty values for secret-like keys in [settings] with
/// [redactedSettingSentinel].
Map<String, Object?> redactSecretSettings(Map<String, Object?> settings) {
  if (settings.isEmpty) {
    return settings;
  }
  return <String, Object?>{
    for (final entry in settings.entries)
      entry.key:
          isSecretLikeSettingKey(entry.key) &&
              entry.value != null &&
              (entry.value is! String || (entry.value as String).isNotEmpty)
          ? redactedSettingSentinel
          : entry.value,
  };
}
