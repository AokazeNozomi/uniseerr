/// Sentinel substituted in serialized API responses for non-empty secret-like
/// per-extension setting values.
const String redactedSettingSentinel = '[REDACTED]';

/// Minimum length required before a secret setting value is eligible for
/// global log-redaction registration.
const int minimumCollectableSecretLength = 6;

const Set<String> _genericNonSecretSettingValues = <String>{
  'bearer',
  'basic',
  'digest',
  'apikey',
  'api_key',
  'api-key',
  'cookie',
  'header',
  'query',
  'oauth',
  'oauth2',
  'manual',
  'default',
  'strict',
  'custom',
  'enabled',
  'disabled',
  'session',
  'refresh',
};

const Set<String> _exactNestedMetadataKeys = <String>{'header'};

const List<String> _secretMetadataKeySuffixes = <String>[
  'type',
  'mode',
  'format',
  'headername',
  'header_name',
  'header-name',
  'name',
  'field',
  'scheme',
  'prefix',
  'strategy',
  'method',
  'policy',
  'enabled',
  'configured',
  'required',
  'expiry',
  'expires',
  'duration',
  'maxage',
  'max_age',
  'max-age',
  'ttl',
  'hint',
];

bool _isSecretMetadataKey(String key, {required bool insideSecretKey}) {
  final trimmed = key.trim();
  final lower = trimmed.toLowerCase();
  if (insideSecretKey && _exactNestedMetadataKeys.contains(lower)) {
    return true;
  }
  for (final suffix in _secretMetadataKeySuffixes) {
    if (lower == suffix) {
      if (insideSecretKey) {
        return true;
      }
      continue;
    }
    if (!lower.endsWith(suffix)) {
      continue;
    }
    final prefixEnd = trimmed.length - suffix.length;
    final precedingChar = trimmed.codeUnitAt(prefixEnd - 1);
    final suffixFirstChar = trimmed.codeUnitAt(prefixEnd);
    final isSeparatorBoundary = precedingChar == 0x5F || precedingChar == 0x2D;
    final isCamelCaseBoundary =
        suffixFirstChar >= 0x41 &&
        suffixFirstChar <= 0x5A &&
        ((precedingChar >= 0x61 && precedingChar <= 0x7A) ||
            (precedingChar >= 0x30 && precedingChar <= 0x39));
    if (isSeparatorBoundary || isCamelCaseBoundary) {
      return true;
    }
  }
  return false;
}

/// Returns `true` when [key] matches a credential, token, header, or cookie
/// naming pattern.
bool isSecretLikeSettingKey(String key) {
  final lower = key.toLowerCase();
  return lower.contains('secret') ||
      lower.contains('password') ||
      lower.contains('apikey') ||
      lower.contains('api_key') ||
      lower.contains('api-key') ||
      lower.contains('authorization') ||
      lower.contains('x-api-key') ||
      lower.contains('passphrase') ||
      lower.contains('private_key') ||
      lower.contains('credential') ||
      lower.contains('token') ||
      lower.contains('cookie');
}

/// Replaces non-empty values for secret-like keys (and nested values under
/// secret-like parent keys) in [settings] with [redactedSettingSentinel].
Map<String, Object?> redactSecretSettings(
  Map<String, Object?> settings, {
  int maxDepth = 16,
}) {
  if (settings.isEmpty) {
    return settings;
  }
  return _redactSettingValue(
    settings,
    insideSecretKey: false,
    depth: 0,
    maxDepth: maxDepth,
  ) as Map<String, Object?>;
}

Object? _redactSettingValue(
  Object? value, {
  required bool insideSecretKey,
  required int depth,
  required int maxDepth,
}) {
  if (value == null) {
    return null;
  }
  if (value is Map) {
    if (depth >= maxDepth) {
      return insideSecretKey
          ? redactedSettingSentinel
          : const <String, Object?>{};
    }
    return <String, Object?>{
      for (final entry in value.entries)
        if (entry.key is String)
          entry.key as String: _redactSettingValue(
            entry.value,
            insideSecretKey:
                insideSecretKey || isSecretLikeSettingKey(entry.key as String),
            depth: depth + 1,
            maxDepth: maxDepth,
          ),
    };
  }
  if (value is List) {
    if (depth >= maxDepth) {
      return insideSecretKey ? redactedSettingSentinel : const <Object?>[];
    }
    return <Object?>[
      for (final item in value)
        _redactSettingValue(
          item,
          insideSecretKey: insideSecretKey,
          depth: depth + 1,
          maxDepth: maxDepth,
        ),
    ];
  }
  if (insideSecretKey && (value is! String || value.isNotEmpty)) {
    return redactedSettingSentinel;
  }
  return value;
}

/// Yields non-empty credential strings stored under secret-like keys
/// (including nested maps and lists under secret-like parent keys), skipping
/// [redactedSettingSentinel], ultra-short strings (`< 6` characters),
/// non-secret metadata keys (such as `tokenType` or `cookieMode`), and generic
/// scheme/enum words (such as `Bearer` or `auto`).
Iterable<String> collectSecretSettingValues(
  Map<String, Object?> settings, {
  int maxDepth = 16,
}) sync* {
  yield* _collectSecretValues(
    settings,
    insideSecretKey: false,
    skipLeafMetadata: false,
    depth: 0,
    maxDepth: maxDepth,
  );
}

Iterable<String> _collectSecretValues(
  Object? value, {
  required bool insideSecretKey,
  required bool skipLeafMetadata,
  required int depth,
  required int maxDepth,
}) sync* {
  if (value == null || depth > maxDepth) {
    return;
  }
  if (value is Map) {
    if (depth == maxDepth) {
      return;
    }
    for (final entry in value.entries) {
      final key = entry.key;
      if (key is! String) {
        continue;
      }
      final isMetadata = _isSecretMetadataKey(
        key,
        insideSecretKey: insideSecretKey,
      );
      yield* _collectSecretValues(
        entry.value,
        insideSecretKey: insideSecretKey || isSecretLikeSettingKey(key),
        skipLeafMetadata: isMetadata,
        depth: depth + 1,
        maxDepth: maxDepth,
      );
    }
    return;
  }
  if (value is List) {
    if (depth == maxDepth) {
      return;
    }
    for (final item in value) {
      yield* _collectSecretValues(
        item,
        insideSecretKey: insideSecretKey,
        skipLeafMetadata: skipLeafMetadata,
        depth: depth + 1,
        maxDepth: maxDepth,
      );
    }
    return;
  }
  if (!insideSecretKey || skipLeafMetadata || value is! String) {
    return;
  }
  final trimmed = value.trim();
  if (value.isEmpty ||
      value == redactedSettingSentinel ||
      trimmed.length < minimumCollectableSecretLength ||
      _genericNonSecretSettingValues.contains(trimmed.toLowerCase())) {
    return;
  }
  yield value;
}

/// Merges [updates] into [existing], recursively preserving existing secret
/// values (including inside nested maps and lists) whenever an incoming secret
/// value equals [redactedSettingSentinel].
Map<String, Object?> mergeExtensionSettings(
  Map<String, Object?> existing,
  Map<String, Object?> updates, {
  int maxDepth = 16,
}) => _mergeSettingMap(
  existing,
  updates,
  insideSecretKey: false,
  depth: 0,
  maxDepth: maxDepth,
);

Map<String, Object?> _mergeSettingMap(
  Map<Object?, Object?> existing,
  Map<Object?, Object?> updates, {
  required bool insideSecretKey,
  required int depth,
  required int maxDepth,
}) {
  final merged = <String, Object?>{
    for (final entry in existing.entries)
      if (entry.key is String) entry.key as String: entry.value,
  };
  if (depth >= maxDepth) {
    return merged;
  }
  for (final entry in updates.entries) {
    final key = entry.key;
    if (key is! String) {
      continue;
    }
    final incoming = entry.value;
    final isSecret = insideSecretKey || isSecretLikeSettingKey(key);
    if (isSecret && incoming == redactedSettingSentinel) {
      continue;
    }
    final previous = existing[key];
    if (incoming is Map) {
      merged[key] = _mergeSettingMap(
        previous is Map ? previous : const <String, Object?>{},
        incoming,
        insideSecretKey: isSecret,
        depth: depth + 1,
        maxDepth: maxDepth,
      );
    } else if (incoming is List) {
      merged[key] = _mergeSettingList(
        previous is List ? previous : const <Object?>[],
        incoming,
        insideSecretKey: isSecret,
        depth: depth + 1,
        maxDepth: maxDepth,
      );
    } else {
      merged[key] = incoming;
    }
  }
  return merged;
}

List<Object?> _mergeSettingList(
  List<Object?> existing,
  List<Object?> updates, {
  required bool insideSecretKey,
  required int depth,
  required int maxDepth,
}) {
  if (depth >= maxDepth) {
    return List<Object?>.of(existing);
  }
  final result = <Object?>[];
  for (var index = 0; index < updates.length; index++) {
    final incoming = updates[index];
    final hasPrevious = index < existing.length;
    final previous = hasPrevious ? existing[index] : null;
    if (insideSecretKey && incoming == redactedSettingSentinel) {
      if (hasPrevious) {
        result.add(previous);
      }
      continue;
    }
    if (incoming is Map) {
      result.add(
        _mergeSettingMap(
          previous is Map ? previous : const <String, Object?>{},
          incoming,
          insideSecretKey: insideSecretKey,
          depth: depth + 1,
          maxDepth: maxDepth,
        ),
      );
    } else if (incoming is List) {
      result.add(
        _mergeSettingList(
          previous is List ? previous : const <Object?>[],
          incoming,
          insideSecretKey: insideSecretKey,
          depth: depth + 1,
          maxDepth: maxDepth,
        ),
      );
    } else {
      result.add(incoming);
    }
  }
  return result;
}
