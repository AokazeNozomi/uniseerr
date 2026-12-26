import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as path_package;

import '../errors/domain_errors.dart';
import '../files/path_safety.dart';
import '../security/secret_redactor.dart';

const int _maximumRawCookiePayloadBytes = 256 * 1024;
const int _maximumCookieCount = 100;
const int _maximumCookieNameLength = 128;
const int _maximumCookieValueLength = 4096;

final RegExp _cookieNamePattern = RegExp(r"^[A-Za-z0-9!#$%&'*+\-.^_`|~]+$");
final RegExp _cookieValuePattern = RegExp(r'^[\x21-\x3a\x3c-\x7e]+$');
final RegExp _domainLabelPattern = RegExp(
  r'^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)*$',
);

String? normalizeProviderCookieDomain(String rawDomain) {
  var candidate = rawDomain.trim().toLowerCase();
  if (candidate.startsWith('.')) {
    candidate = candidate.substring(1);
  }
  if (candidate.isEmpty ||
      candidate.endsWith('.') ||
      !_domainLabelPattern.hasMatch(candidate)) {
    return null;
  }
  return candidate;
}

/// Parse only the exact secure scopes declared by a trusted provider.
List<ProviderCookie> parseScopedSession(
  List<Object?> entries,
  String domain, {
  String? downloadDomain,
  DateTime Function()? clock,
}) {
  final parsed = <ProviderCookie>[];
  for (final scope in {domain, ?downloadDomain}) {
    final subset = entries
        .whereType<Map<String, Object?>>()
        .where((item) => item['domain'] == scope)
        .toList();
    if (subset.isEmpty) {
      throw const ValidationError('Missing provider session scope.');
    }
    parsed.addAll(
      parseCookieHeaderOrNetscapeOrJson(
        jsonEncode(subset),
        domain: scope,
        clock: clock,
      ),
    );
  }
  if (parsed.length != entries.length ||
      parsed.length > _maximumCookieCount ||
      parsed.any((cookie) => !cookie.secure || !cookie.httpOnly)) {
    throw const ValidationError('Invalid provider session scope.');
  }
  return parsed;
}

/// Filters [cookies] strictly to valid, non-empty, non-expired entries.
List<ProviderCookie> filterValidProviderCookies(
  Iterable<ProviderCookie> cookies, {
  DateTime? now,
}) {
  final referenceTime = (now ?? DateTime.now()).toUtc();
  final filtered = <ProviderCookie>[];
  for (final cookie in cookies) {
    final normalized = _normalizeValidCookie(cookie, referenceTime);
    if (normalized != null) {
      filtered.add(normalized);
      if (filtered.length >= _maximumCookieCount) {
        break;
      }
    }
  }
  return List<ProviderCookie>.unmodifiable(filtered);
}

/// Parses browser cookie exports (JSON array, Netscape `cookies.txt`, or raw
/// `Cookie:` header) and strictly filters to non-empty, non-expired cookies for the declared domain.
///
/// Cookie values are never included in thrown error messages.
List<ProviderCookie> parseCookieHeaderOrNetscapeOrJson(
  String rawInput, {
  required String domain,
  DateTime Function()? clock,
}) {
  final encodedLength = utf8.encode(rawInput).length;
  if (encodedLength > _maximumRawCookiePayloadBytes) {
    throw const ValidationError(
      'Provider cookie payload exceeds maximum size.',
    );
  }
  final trimmed = rawInput.trim();
  if (trimmed.isEmpty) {
    return const <ProviderCookie>[];
  }

  final referenceTime = (clock ?? DateTime.now)().toUtc();
  final List<ProviderCookie> parsed;
  if (trimmed.startsWith('[')) {
    parsed = _parseJsonCookieArray(trimmed);
  } else if (_looksLikeNetscapeCookies(trimmed)) {
    parsed = _parseNetscapeCookies(trimmed);
  } else {
    parsed = _parseCookieHeader(trimmed, domain);
  }
  return filterValidProviderCookies(parsed, now: referenceTime)
      .where(
        (cookie) =>
            cookie.domain == domain || cookie.domain.endsWith('.$domain'),
      )
      .toList();
}

bool _looksLikeNetscapeCookies(String input) {
  for (final line in const LineSplitter().convert(input)) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) {
      continue;
    }
    if (trimmed.startsWith('# Netscape HTTP Cookie File') ||
        trimmed.startsWith('#HttpOnly_')) {
      return true;
    }
    if (!trimmed.startsWith('#') && line.split('\t').length >= 7) {
      return true;
    }
  }
  return false;
}

List<ProviderCookie> _parseJsonCookieArray(String input) {
  final Object? decoded;
  try {
    decoded = jsonDecode(input);
  } on FormatException {
    throw const ValidationError('Invalid JSON in Provider cookie export.');
  }
  if (decoded is! List) {
    throw const ValidationError(
      'Provider cookie JSON export must be an array.',
    );
  }

  final cookies = <ProviderCookie>[];
  for (final entry in decoded) {
    if (entry is! Map) {
      continue;
    }
    final name = entry['name'];
    final value = entry['value'];
    final domain = entry['domain'];
    if (name is! String || value is! String || domain is! String) {
      continue;
    }
    final rawPath = entry['path'];
    final rawSecure = entry['secure'];
    final rawHttpOnly = entry['httpOnly'];
    final isSession = entry['session'] == true;
    final DateTime? expiresAt;
    if (isSession) {
      expiresAt = null;
    } else {
      try {
        expiresAt = _parseExpiration(
          entry['expirationDate'] ?? entry['expiresAt'] ?? entry['expires'],
        );
      } on FormatException {
        // Fail closed when an explicit expiration timestamp is invalid or
        // outside Dart's supported DateTime range instead of promoting the
        // cookie to a non-expiring session cookie.
        continue;
      }
    }
    cookies.add(
      ProviderCookie(
        name: name,
        value: value,
        domain: domain,
        path: rawPath is String && rawPath.trim().isNotEmpty
            ? rawPath.trim()
            : '/',
        expiresAt: expiresAt,
        secure: rawSecure is bool ? rawSecure : true,
        httpOnly: rawHttpOnly is bool ? rawHttpOnly : false,
      ),
    );
  }
  return cookies;
}

List<ProviderCookie> _parseNetscapeCookies(String input) {
  final cookies = <ProviderCookie>[];
  for (final rawLine in const LineSplitter().convert(input)) {
    final trimmed = rawLine.trim();
    if (trimmed.isEmpty) {
      continue;
    }
    var line = rawLine;
    var httpOnly = false;
    if (trimmed.startsWith('#HttpOnly_')) {
      httpOnly = true;
      line = trimmed.substring('#HttpOnly_'.length);
    } else if (trimmed.startsWith('#')) {
      continue;
    }
    final fields = line.split('\t');
    if (fields.length < 7) {
      continue;
    }
    final domain = fields[0].trim();
    final path = fields[2].trim();
    final secure = fields[3].trim().toUpperCase() == 'TRUE';
    final rawExpiration = fields[4].trim();
    final name = fields[5].trim();
    final value = fields.sublist(6).join('\t').trim();
    final DateTime? expiresAt;
    try {
      expiresAt = _parseNetscapeExpiration(rawExpiration);
    } on FormatException {
      // Fail closed on invalid or out-of-range expiration timestamps.
      continue;
    }
    cookies.add(
      ProviderCookie(
        name: name,
        value: value,
        domain: domain,
        path: path.isNotEmpty ? path : '/',
        expiresAt: expiresAt,
        secure: secure,
        httpOnly: httpOnly,
      ),
    );
  }
  return cookies;
}

List<ProviderCookie> _parseCookieHeader(String input, String domain) {
  if (input.contains('\r') || input.contains('\n') || input.contains('\x00')) {
    throw const ValidationError(
      'Provider Cookie header contains invalid control characters.',
    );
  }
  var headerBody = input;
  if (headerBody.length >= 7 &&
      headerBody.substring(0, 7).toLowerCase() == 'cookie:') {
    headerBody = headerBody.substring(7).trim();
  }
  final cookies = <ProviderCookie>[];
  for (final segment in headerBody.split(';')) {
    final separatorIndex = segment.indexOf('=');
    if (separatorIndex <= 0) {
      continue;
    }
    final name = segment.substring(0, separatorIndex).trim();
    final value = segment.substring(separatorIndex + 1).trim();
    if (name.isEmpty || value.isEmpty) {
      continue;
    }
    cookies.add(
      ProviderCookie(
        name: name,
        value: value,
        domain: domain,
        path: '/',
        secure: true,
        httpOnly: false,
      ),
    );
  }
  return cookies;
}

DateTime? _parseExpiration(Object? rawExpiration) {
  if (rawExpiration == null) {
    return null;
  }
  if (rawExpiration is num) {
    if (!rawExpiration.isFinite) {
      throw const FormatException('Cookie expiration is not finite.');
    }
    if (rawExpiration == 0) {
      return null;
    }
    if (rawExpiration < 0) {
      throw const FormatException('Cookie expiration is negative.');
    }
    // Treat values above year 3000 in seconds as millisecond timestamps.
    final parsed = rawExpiration > 32503680000
        ? tryDateTimeFromEpochMilliseconds(rawExpiration)
        : tryDateTimeFromEpochSeconds(rawExpiration);
    if (parsed == null) {
      throw const FormatException('Cookie expiration is out of range.');
    }
    return parsed;
  }
  if (rawExpiration is String) {
    final cleaned = rawExpiration.trim();
    if (cleaned.isEmpty) {
      return null;
    }
    final numeric = num.tryParse(cleaned);
    if (numeric != null) {
      return _parseExpiration(numeric);
    }
    final parsed = DateTime.tryParse(cleaned)?.toUtc();
    if (parsed == null) {
      throw const FormatException('Cookie expiration string is invalid.');
    }
    return parsed;
  }
  throw const FormatException('Unsupported cookie expiration type.');
}

DateTime? _parseNetscapeExpiration(String rawExpiration) {
  if (rawExpiration.isEmpty || rawExpiration == '0') {
    return null;
  }
  final seconds = int.tryParse(rawExpiration);
  if (seconds == null || seconds < 0) {
    throw const FormatException('Netscape cookie expiration is invalid.');
  }
  final parsed = tryDateTimeFromEpochSeconds(seconds);
  if (parsed == null) {
    throw const FormatException('Netscape cookie expiration is out of range.');
  }
  return parsed;
}

ProviderCookie? _normalizeValidCookie(ProviderCookie cookie, DateTime now) {
  final normalizedDomain = normalizeProviderCookieDomain(cookie.domain);
  if (normalizedDomain == null) {
    return null;
  }
  final name = cookie.name.trim();
  final value = cookie.value.trim();
  if (name.isEmpty ||
      name.length > _maximumCookieNameLength ||
      !_cookieNamePattern.hasMatch(name)) {
    return null;
  }
  if (value.isEmpty ||
      value.length > _maximumCookieValueLength ||
      !_cookieValuePattern.hasMatch(value)) {
    return null;
  }
  if (cookie.isExpired(now)) {
    return null;
  }
  final path = cookie.path.trim();
  final normalizedPath =
      path.startsWith('/') && !_containsControlCharacters(path) ? path : '/';
  return ProviderCookie(
    name: name,
    value: value,
    domain: normalizedDomain,
    path: normalizedPath,
    expiresAt: cookie.expiresAt?.toUtc(),
    secure: cookie.secure,
    httpOnly: cookie.httpOnly,
  );
}

bool _containsControlCharacters(String value) {
  for (var index = 0; index < value.length; index++) {
    final codeUnit = value.codeUnitAt(index);
    if (codeUnit < 0x20 || codeUnit == 0x7f) {
      return true;
    }
  }
  return false;
}

/// Per-user isolated `0600` JSON cookie file storage with atomic writes.
///
/// On POSIX systems, the temporary file is created empty and locked down to
/// `0600` before any cookie payload is written, then atomically renamed onto
/// the target path so secrets never exist on disk with world-readable bits.
class ProviderCookieStore {
  ProviderCookieStore(this.file, {DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final File file;
  final DateTime Function() _clock;
  static final Random _random = Random.secure();

  static final String _privateModeOctal = privateFileMode
      .toRadixString(8)
      .padLeft(4, '0');

  /// Atomically filters and writes [cookies] to [file] with `0600` mode on
  /// POSIX platforms without blocking the event loop.
  Future<void> save(
    List<ProviderCookie> cookies, {
    void Function()? beforeCommit,
  }) async {
    await _rejectSymlinksAsync();
    final payload = _encodeCookiePayload(cookies);
    final parentDirectory = file.parent;
    if (!await parentDirectory.exists()) {
      await parentDirectory.create(recursive: true);
    }
    final temporaryFile = _createTemporaryFile(parentDirectory);

    try {
      // Create empty file first and restrict permissions before writing any
      // secret bytes so no 0644 secret exposure window occurs.
      await temporaryFile.create(exclusive: true);
      if (!Platform.isWindows) {
        final chmodResult = await Process.run('chmod', <String>[
          _privateModeOctal,
          '--',
          temporaryFile.path,
        ]);
        if (chmodResult.exitCode != 0) {
          throw const FileSystemException(
            'Failed to set 0600 permissions on Provider cookie temporary file.',
          );
        }
      }
      final handle = await temporaryFile.open(mode: FileMode.writeOnly);
      try {
        await handle.writeString(payload);
        await handle.flush();
      } finally {
        await handle.close();
      }
      if (beforeCommit == null) {
        await temporaryFile.rename(file.path);
      } else {
        // No event-loop turn between checking a receiver revision and publication.
        beforeCommit();
        temporaryFile.renameSync(file.path);
      }
    } on Object {
      if (await temporaryFile.exists()) {
        try {
          await temporaryFile.delete();
        } on FileSystemException {
          // Best-effort cleanup of failed temporary file.
        }
      }
      rethrow;
    }
  }

  /// Synchronous variant of [save].
  void saveSync(List<ProviderCookie> cookies) {
    _rejectSymlinks();
    final payload = _encodeCookiePayload(cookies);

    final parentDirectory = file.parent;
    if (!parentDirectory.existsSync()) {
      parentDirectory.createSync(recursive: true);
    }
    final temporaryFile = _createTemporaryFile(parentDirectory);

    try {
      // Create empty file first and restrict permissions before writing any
      // secret bytes so no 0644 secret exposure window occurs.
      temporaryFile.createSync(exclusive: true);
      if (!Platform.isWindows) {
        final chmodResult = Process.runSync('chmod', <String>[
          _privateModeOctal,
          '--',
          temporaryFile.path,
        ]);
        if (chmodResult.exitCode != 0) {
          throw const FileSystemException(
            'Failed to set 0600 permissions on Provider cookie temporary file.',
          );
        }
      }
      final handle = temporaryFile.openSync(mode: FileMode.writeOnly);
      try {
        handle.writeStringSync(payload);
        handle.flushSync();
      } finally {
        handle.closeSync();
      }
      temporaryFile.renameSync(file.path);
    } on Object {
      if (temporaryFile.existsSync()) {
        try {
          temporaryFile.deleteSync();
        } on FileSystemException {
          // Best-effort cleanup of failed temporary file.
        }
      }
      rethrow;
    }
  }

  /// Loads and re-filters persisted cookies from [file] asynchronously.
  ///
  /// Returns an empty list if [file] does not exist, is a symlink, or cannot
  /// be parsed cleanly.
  Future<List<ProviderCookie>> load() async {
    if (await _isSymlinkAsync(file.parent.path) ||
        await _isSymlinkAsync(file.path)) {
      return const <ProviderCookie>[];
    }
    if (!await file.exists()) {
      return const <ProviderCookie>[];
    }
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file ||
        stat.size > _maximumRawCookiePayloadBytes * 2) {
      return const <ProviderCookie>[];
    }
    final String rawContent;
    try {
      rawContent = await file.readAsString();
    } on Object {
      return const <ProviderCookie>[];
    }
    return _decodeStoredCookies(rawContent);
  }

  /// Synchronous variant of [load].
  List<ProviderCookie> loadSync() {
    if (_isSymlink(file.parent.path) || _isSymlink(file.path)) {
      return const <ProviderCookie>[];
    }
    if (!file.existsSync()) {
      return const <ProviderCookie>[];
    }
    final stat = file.statSync();
    if (stat.type != FileSystemEntityType.file ||
        stat.size > _maximumRawCookiePayloadBytes * 2) {
      return const <ProviderCookie>[];
    }
    final String rawContent;
    try {
      rawContent = file.readAsStringSync();
    } on Object {
      return const <ProviderCookie>[];
    }
    return _decodeStoredCookies(rawContent);
  }

  /// Deletes the persisted cookie file asynchronously if present.
  Future<void> clear() async {
    if (await _isSymlinkAsync(file.path) || await file.exists()) {
      await file.delete();
    }
  }

  /// Synchronous variant of [clear].
  void clearSync() {
    if (_isSymlink(file.path) || file.existsSync()) {
      file.deleteSync();
    }
  }

  /// Registers every cookie value in [cookies] with [redactor].
  void registerWithRedactor(
    SecretRedactor redactor,
    Iterable<ProviderCookie> cookies,
  ) {
    for (final cookie in cookies) {
      redactor.registerEphemeral(cookie.value);
    }
  }

  String _encodeCookiePayload(List<ProviderCookie> cookies) {
    final filtered = filterValidProviderCookies(cookies, now: _clock());
    return jsonEncode(<String, Object?>{
      'version': 1,
      'cookies': filtered.map((cookie) => cookie.toJson()).toList(),
    });
  }

  List<ProviderCookie> _decodeStoredCookies(String rawContent) {
    final Object? decoded;
    try {
      decoded = jsonDecode(rawContent);
    } on Object {
      return const <ProviderCookie>[];
    }
    final List<Object?>? rawCookies;
    if (decoded is Map && decoded['cookies'] is List) {
      rawCookies = decoded['cookies'] as List<Object?>;
    } else if (decoded is List) {
      rawCookies = decoded;
    } else {
      return const <ProviderCookie>[];
    }

    final cookies = <ProviderCookie>[];
    for (final entry in rawCookies) {
      if (entry is Map) {
        try {
          final typed = <String, Object?>{
            for (final item in entry.entries)
              if (item.key is String) item.key as String: item.value,
          };
          cookies.add(ProviderCookie.fromJson(typed));
        } on FormatException {
          continue;
        } on ArgumentError {
          continue;
        }
      }
    }
    return filterValidProviderCookies(cookies, now: _clock());
  }

  File _createTemporaryFile(Directory parentDirectory) {
    final randomHex = List<String>.generate(
      8,
      (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final temporaryPath = path_package.join(
      parentDirectory.path,
      '.${path_package.basename(file.path)}.$randomHex.tmp',
    );
    return File(temporaryPath);
  }

  Future<void> _rejectSymlinksAsync() async {
    if (await _isSymlinkAsync(file.parent.path) ||
        await _isSymlinkAsync(file.path)) {
      throw const ValidationError(
        'Refusing to write Provider session cookies through a symlink.',
      );
    }
  }

  void _rejectSymlinks() {
    if (_isSymlink(file.parent.path) || _isSymlink(file.path)) {
      throw const ValidationError(
        'Refusing to write Provider session cookies through a symlink.',
      );
    }
  }

  static Future<bool> _isSymlinkAsync(String entityPath) async =>
      await FileSystemEntity.type(entityPath, followLinks: false) ==
      FileSystemEntityType.link;

  static bool _isSymlink(String entityPath) =>
      FileSystemEntity.typeSync(entityPath, followLinks: false) ==
      FileSystemEntityType.link;

  @override
  String toString() => 'ProviderCookieStore(${file.path})';
}

/// Minimum milliseconds since Unix epoch accepted by Dart's [DateTime].
const int minDateTimeMilliseconds = -8640000000000000;

/// Maximum milliseconds since Unix epoch accepted by Dart's [DateTime].
const int maxDateTimeMilliseconds = 8640000000000000;

const double _minDateTimeSeconds = minDateTimeMilliseconds / 1000;
const double _maxDateTimeSeconds = maxDateTimeMilliseconds / 1000;

/// Converts Unix epoch [milliseconds] to a UTC [DateTime], returning `null`
/// when non-finite or outside Dart's supported [DateTime] range.
DateTime? tryDateTimeFromEpochMilliseconds(num milliseconds) {
  if (!milliseconds.isFinite ||
      milliseconds < minDateTimeMilliseconds ||
      milliseconds > maxDateTimeMilliseconds) {
    return null;
  }
  return DateTime.fromMillisecondsSinceEpoch(milliseconds.round(), isUtc: true);
}

/// Converts Unix epoch [seconds] to a UTC [DateTime], returning `null` when
/// non-finite or outside Dart's supported [DateTime] range.
DateTime? tryDateTimeFromEpochSeconds(num seconds) {
  if (!seconds.isFinite ||
      seconds < _minDateTimeSeconds ||
      seconds > _maxDateTimeSeconds) {
    return null;
  }
  return tryDateTimeFromEpochMilliseconds(seconds * 1000);
}

/// Immutable Provider cookie entry whose [toString] never exposes [value].
@immutable
final class ProviderCookie {
  const ProviderCookie({
    required this.name,
    required this.value,
    required this.domain,
    this.path = '/',
    this.expiresAt,
    this.secure = true,
    this.httpOnly = false,
  });

  factory ProviderCookie.fromJson(Map<String, Object?> json) {
    final name = json['name'];
    final value = json['value'];
    final domain = json['domain'];
    if (name is! String || value is! String || domain is! String) {
      throw const FormatException(
        'Provider cookie JSON requires string name, value, and domain fields.',
      );
    }
    final rawPath = json['path'];
    final rawExpiresAt = json['expiresAt'];
    DateTime? expiresAt;
    if (rawExpiresAt is String && rawExpiresAt.trim().isNotEmpty) {
      expiresAt = DateTime.parse(rawExpiresAt.trim()).toUtc();
    } else if (rawExpiresAt is num) {
      if (rawExpiresAt == 0) {
        expiresAt = null;
      } else {
        if (rawExpiresAt < 0) {
          throw const FormatException(
            'Provider cookie expiresAt must be non-negative.',
          );
        }
        expiresAt = tryDateTimeFromEpochSeconds(rawExpiresAt);
        if (expiresAt == null) {
          throw const FormatException(
            'Provider cookie expiresAt is outside the supported DateTime range.',
          );
        }
      }
    }
    final rawSecure = json['secure'];
    final rawHttpOnly = json['httpOnly'];
    return ProviderCookie(
      name: name,
      value: value,
      domain: domain,
      path: rawPath is String && rawPath.isNotEmpty ? rawPath : '/',
      expiresAt: expiresAt,
      secure: rawSecure is bool ? rawSecure : true,
      httpOnly: rawHttpOnly is bool ? rawHttpOnly : false,
    );
  }

  final String name;
  final String value;
  final String domain;
  final String path;
  final DateTime? expiresAt;
  final bool secure;
  final bool httpOnly;

  /// Returns `true` if [expiresAt] is set and at or before [now].
  bool isExpired([DateTime? now]) {
    final expiration = expiresAt;
    if (expiration == null) {
      return false;
    }
    final reference = (now ?? DateTime.now()).toUtc();
    return !expiration.toUtc().isAfter(reference);
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'value': value,
    'domain': domain,
    'path': path,
    'expiresAt': expiresAt?.toUtc().toIso8601String(),
    'secure': secure,
    'httpOnly': httpOnly,
  };

  @override
  String toString() =>
      'ProviderCookie(name: $name, domain: $domain, path: $path, '
      'secure: $secure, httpOnly: $httpOnly, value: [REDACTED])';
}
