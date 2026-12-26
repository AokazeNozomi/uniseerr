import 'dart:collection';

/// Redacts registered secret values and sensitive HTTP headers from strings
/// and nested JSON-like structures.
class SecretRedactor {
  SecretRedactor([Iterable<String> initialSecrets = const <String>[]]) {
    for (final secret in initialSecrets) {
      register(secret);
    }
  }

  static const String replacement = '[REDACTED]';
  static const int minimumSecretLength = 4;
  static const int defaultMaxEphemeralSecrets = 512;

  static const Set<String> _sensitiveHeaderNames = <String>{
    'authorization',
    'proxy-authorization',
    'cookie',
    'set-cookie',
    'x-api-key',
    'x-runner-token',
  };

  static final RegExp _sensitiveHeaderPattern = RegExp(
    r'''(?:(["'])((?:proxy-)?authorization|cookie|set-cookie|x-api-key|x-runner-token)\1(\s*:\s*)(["'])(?:\\.|(?!\4)[^\\\r\n])*\4)|(?:(?:^|(?<=[\s{,;]))((?:proxy-)?authorization|cookie|set-cookie|x-api-key|x-runner-token)(\s*:\s*)[^\r\n]+)''',
    caseSensitive: false,
    multiLine: true,
  );

  final Set<String> _secrets = <String>{};
  final LinkedHashSet<String> _ephemeralSecrets = LinkedHashSet<String>();
  List<String>? _sortedSecrets;

  /// Registers a permanent literal secret string. Strings shorter than 4
  /// characters are ignored to avoid over-redacting unrelated content.
  void register(String? secret) {
    if (secret == null || secret.length < minimumSecretLength) {
      return;
    }
    _ephemeralSecrets.remove(secret);
    if (_secrets.add(secret)) {
      _sortedSecrets = null;
    }
  }

  /// Registers a short-lived rotating secret (such as an OIDC token or session
  /// cookie) in a bounded FIFO cache so long-running processes do not leak
  /// unbounded memory.
  void registerEphemeral(
    String? secret, {
    int maxEntries = defaultMaxEphemeralSecrets,
  }) {
    if (secret == null ||
        secret.length < minimumSecretLength ||
        _secrets.contains(secret)) {
      return;
    }
    _ephemeralSecrets.remove(secret);
    _ephemeralSecrets.add(secret);
    while (_ephemeralSecrets.length > maxEntries) {
      _ephemeralSecrets.remove(_ephemeralSecrets.first);
    }
    _sortedSecrets = null;
  }

  /// Removes a previously registered secret (for example, when an API key is
  /// revoked).
  void unregister(String? secret) {
    if (secret == null || secret.isEmpty) {
      return;
    }
    final removedPermanent = _secrets.remove(secret);
    final removedEphemeral = _ephemeralSecrets.remove(secret);
    if (removedPermanent || removedEphemeral) {
      _sortedSecrets = null;
    }
  }

  /// Registers the password component (raw and percent-decoded) from a URL such
  /// as an HTTP or SOCKS proxy URL.
  void registerUrl(String? rawUrl) {
    if (rawUrl == null || rawUrl.isEmpty) {
      return;
    }
    final parsed = Uri.tryParse(rawUrl);
    final rawPassword =
        _extractRawPassword(parsed?.userInfo) ??
        _extractRawPasswordFromAuthority(rawUrl);
    if (rawPassword == null || rawPassword.isEmpty) {
      return;
    }
    register(rawPassword);
    try {
      final decoded = Uri.decodeComponent(rawPassword);
      if (decoded != rawPassword) {
        register(decoded);
      }
    } on ArgumentError {
      // Malformed percent-encoding: raw password is already registered.
    }
  }

  /// Redacts sensitive HTTP header values and all registered secrets from
  /// [input].
  String redactString(String input) {
    if (input.isEmpty) {
      return input;
    }
    var result = input.replaceAllMapped(_sensitiveHeaderPattern, (match) {
      final jsonKeyQuote = match.group(1);
      final jsonKey = match.group(2);
      final jsonSeparator = match.group(3);
      final jsonValueQuote = match.group(4);
      if (jsonKey != null) {
        return '$jsonKeyQuote$jsonKey$jsonKeyQuote'
            '$jsonSeparator$jsonValueQuote$replacement$jsonValueQuote';
      }
      return '${match.group(5)}${match.group(6)}$replacement';
    });
    final secrets = _sortedSecrets ??= (<String>{
      ..._secrets,
      ..._ephemeralSecrets,
    }.toList()..sort((left, right) => right.length.compareTo(left.length)));
    for (final secret in secrets) {
      if (result.contains(secret)) {
        result = result.replaceAll(secret, replacement);
      }
    }
    return result;
  }

  /// Recursively redacts strings and sensitive header entries inside nested
  /// [Map] and [List] structures without mutating the input.
  Object? redactValue(Object? value) {
    if (value is String) {
      return redactString(value);
    }
    if (value is Map) {
      final result = <Object?, Object?>{};
      for (final entry in value.entries) {
        final key = entry.key;
        if (key is String &&
            _sensitiveHeaderNames.contains(key.trim().toLowerCase())) {
          result[key] = replacement;
        } else {
          result[key] = redactValue(entry.value);
        }
      }
      return result;
    }
    if (value is List) {
      return value.map<Object?>(redactValue).toList(growable: false);
    }
    return value;
  }

  static String? _extractRawPassword(String? userInfo) {
    if (userInfo == null || userInfo.isEmpty) {
      return null;
    }
    final colonIndex = userInfo.indexOf(':');
    if (colonIndex < 0 || colonIndex == userInfo.length - 1) {
      return null;
    }
    return userInfo.substring(colonIndex + 1);
  }

  static String? _extractRawPasswordFromAuthority(String rawUrl) {
    final schemeSeparator = rawUrl.indexOf('://');
    if (schemeSeparator < 0) {
      return null;
    }
    final authorityStart = schemeSeparator + 3;
    var authorityEnd = rawUrl.length;
    for (final delimiter in const <String>['/', '?', '#']) {
      final index = rawUrl.indexOf(delimiter, authorityStart);
      if (index >= 0 && index < authorityEnd) {
        authorityEnd = index;
      }
    }
    final authority = rawUrl.substring(authorityStart, authorityEnd);
    final atIndex = authority.lastIndexOf('@');
    if (atIndex < 0) {
      return null;
    }
    return _extractRawPassword(authority.substring(0, atIndex));
  }
}
