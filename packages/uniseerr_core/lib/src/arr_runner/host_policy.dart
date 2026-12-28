import 'dart:async';
import 'dart:io';

import '../errors/domain_errors.dart';
import '../security/public_http_client.dart';
import '../security/url_policy.dart';

export '../files/path_safety.dart'
    show
        isUnixSymlinkMode,
        isUnsupportedUnixFileMode,
        validateStrictFilename,
        validateStrictRelativePath;
export '../security/url_policy.dart'
    show
        canonicalizeAllowedHosts,
        containsControlCharacters,
        isHostAllowedByPatterns,
        isReservedOrSingleLabelDomain,
        normalizeAllowedHosts;

final RegExp _whitespacePattern = RegExp(r'\s');
final RegExp _safeIdentifierPattern = RegExp(
  r'^[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}$',
);

/// Returns `true` when [host] is explicitly allowed by [allowedHosts].
///
/// Supports exact matches, public IPv4/IPv6 literals, and `*.example.com`
/// subdomain wildcards. Never matches bare `*`, sibling suffix spoofs like
/// `notexample.com`, or IP literals against wildcard patterns.
bool hostAllowed(String host, List<String> allowedHosts) =>
    isHostAllowedByPatterns(host, allowedHosts);

/// Validates [rawUrl] against public HTTP(S) policy, rejecting single-label
/// hostnames, reserved internal domains, and non-public IP literals.
Uri validatePublicHttpUrlWithDomainPolicy(String rawUrl) {
  final parsed = validateStrictPublicHttpUrl(rawUrl);
  if (parsed == null) {
    throw const ForbiddenError(
      'Request URL is blocked by outbound public URL policy.',
    );
  }
  if (parseIpAddress(parsed.host) == null &&
      !isValidPublicDomainName(parsed.host.toLowerCase())) {
    throw ForbiddenError(
      'Host "${parsed.host}" is blocked by internal domain policy.',
    );
  }
  return parsed;
}

/// Validates [rawUrl] against both public HTTP(S) domain policy and
/// [allowedHosts].
Uri validateAllowedPublicHttpUrl(
  String rawUrl, {
  required List<String> allowedHosts,
}) {
  if (allowedHosts.isEmpty) {
    throw const ForbiddenError('Outbound request blocked: empty allowedHosts.');
  }
  final parsed = validatePublicHttpUrlWithDomainPolicy(rawUrl);
  if (!hostAllowed(parsed.host, allowedHosts)) {
    throw ForbiddenError(
      'Host "${parsed.host}" is not permitted by allowedHosts.',
    );
  }
  return parsed;
}

/// Resolves [host] via DNS (or parses an IP literal) and fails closed if any
/// resulting address is non-public or if [host] is single-label or reserved.
///
/// Returns the verified list of resolved [InternetAddress] instances.
Future<List<InternetAddress>> assertPublicHostResolution(
  String host, {
  DnsLookup? dnsLookup,
  Duration timeout = const Duration(seconds: 10),
  String label = 'Outbound host',
}) async {
  var normalized = host.trim();
  if (normalized.isEmpty ||
      containsControlCharacters(normalized) ||
      _whitespacePattern.hasMatch(normalized)) {
    throw ForbiddenError('$label "$host" is invalid.');
  }
  if (normalized.startsWith('[') && normalized.endsWith(']')) {
    normalized = normalized.substring(1, normalized.length - 1);
  }
  final literalAddress = parseIpAddress(normalized);
  if (literalAddress != null) {
    if (!isPublicIpAddress(literalAddress)) {
      throw ForbiddenError('$label "$host" is blocked: non-public IP address.');
    }
    return <InternetAddress>[unwrapIpv4MappedAddress(literalAddress)];
  }
  if (isReservedOrSingleLabelDomain(normalized)) {
    throw ForbiddenError(
      '$label "$host" is blocked by internal domain policy.',
    );
  }

  final resolver = dnsLookup ?? InternetAddress.lookup;
  final List<InternetAddress> addresses;
  try {
    addresses = await resolver(normalized).timeout(timeout);
  } on TimeoutException {
    throw const UpstreamError('Outbound DNS lookup timed out.');
  } on SocketException catch (error) {
    throw ForbiddenError(
      'DNS resolution failed for "$normalized": ${error.message}',
    );
  }
  if (addresses.isEmpty) {
    throw ForbiddenError('DNS resolution returned no addresses for "$host".');
  }
  final unwrapped = <InternetAddress>[];
  for (final address in addresses) {
    if (!isPublicIpAddress(address)) {
      throw ForbiddenError(
        '$label "$host" resolved to a non-public IP address.',
      );
    }
    unwrapped.add(unwrapIpv4MappedAddress(address));
  }
  return unwrapped;
}

/// Validates an identifier used for staged artifacts or extension metadata.
String validateSafeIdentifier(String rawId, {required String fieldName}) {
  final value = rawId.trim();
  if (!_safeIdentifierPattern.hasMatch(value) || value.contains('..')) {
    throw ValidationError('Invalid $fieldName: "$rawId".');
  }
  return value;
}

/// Validates an optional outbound HTTP(S) proxy URI configured via
/// `JP_PROXY_URL`. Rejects non-HTTP(S) schemes, control characters,
/// whitespace, backslashes, single-label/reserved internal hostnames, and
/// non-public IP literals.
Uri validateProxyUri(String rawProxyUrl) {
  final trimmed = rawProxyUrl.trim();
  if (trimmed.isEmpty ||
      containsControlCharacters(rawProxyUrl) ||
      rawProxyUrl.contains(r'\') ||
      _whitespacePattern.hasMatch(trimmed)) {
    throw const ValidationError(
      'JP_PROXY_URL must be a valid HTTP(S) URL without control characters, whitespace, or backslashes.',
    );
  }
  final parsed = Uri.tryParse(trimmed);
  if (parsed == null || !parsed.hasScheme || parsed.host.isEmpty) {
    throw const ValidationError('JP_PROXY_URL must be a valid HTTP(S) URL.');
  }
  final scheme = parsed.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') {
    throw const ValidationError('JP_PROXY_URL must use http or https scheme.');
  }
  var host = parsed.host.toLowerCase();
  final hadTrailingDot = host.endsWith('.') && !host.contains(':');
  if (hadTrailingDot) {
    host = host.substring(0, host.length - 1);
  }
  final literalIp = parseIpAddress(host);
  if (literalIp != null) {
    if (!isPublicIpAddress(literalIp)) {
      throw const ForbiddenError(
        'JP_PROXY_URL must not target a non-public IP address.',
      );
    }
    if (hadTrailingDot) {
      throw const ForbiddenError(
        'JP_PROXY_URL must not use a trailing dot on an IP literal.',
      );
    }
  } else if (!isValidPublicDomainName(host)) {
    throw ForbiddenError(
      'JP_PROXY_URL host "${parsed.host}" is blocked by internal domain policy.',
    );
  }
  return parsed;
}

/// Formats a `host:port` authority from a validated proxy [Uri].
String formatProxyAuthority(Uri proxyUri) {
  final port = proxyUri.hasPort
      ? proxyUri.port
      : (proxyUri.scheme.toLowerCase() == 'https' ? 443 : 80);
  final host = proxyUri.host.contains(':')
      ? '[${proxyUri.host}]'
      : proxyUri.host;
  return '$host:$port';
}

/// Converts a decoded JSON map into a `Map<String, Object?>` recursively,
/// rejecting non-string keys.
Map<String, Object?> requireStringKeyMap(Object? raw, String fieldName) {
  if (raw is! Map) {
    throw FormatException('Expected object for "$fieldName".');
  }
  final result = <String, Object?>{};
  for (final entry in raw.entries) {
    final key = entry.key;
    if (key is! String) {
      throw FormatException('Expected string key in "$fieldName".');
    }
    result[key] = _normalizeJsonValue(entry.value, '$fieldName.$key');
  }
  return result;
}

Object? _normalizeJsonValue(Object? value, String path) {
  if (value == null || value is bool || value is int || value is String) {
    return value;
  }
  if (value is double) {
    if (value.isFinite &&
        value.truncateToDouble() == value &&
        value >= -9007199254740991.0 &&
        value <= 9007199254740991.0) {
      return value.toInt();
    }
    return value;
  }
  if (value is List) {
    return value
        .map((item) => _normalizeJsonValue(item, path))
        .toList(growable: false);
  }
  if (value is Map) {
    return requireStringKeyMap(value, path);
  }
  throw FormatException('Unsupported non-JSON value at "$path".');
}

/// Converts a header map while rejecting CR/LF/control characters.
Map<String, String> sanitizeHttpHeaders(
  Object? rawHeaders, {
  String fieldName = 'headers',
}) {
  if (rawHeaders == null) {
    return const <String, String>{};
  }
  if (rawHeaders is! Map) {
    throw ValidationError('Expected object for "$fieldName".');
  }
  final result = <String, String>{};
  for (final entry in rawHeaders.entries) {
    final key = entry.key;
    final value = entry.value;
    if (key is! String || value is! String) {
      throw ValidationError('Header names and values must be strings.');
    }
    final trimmedKey = key.trim();
    if (trimmedKey.isEmpty ||
        containsControlCharacters(trimmedKey) ||
        _whitespacePattern.hasMatch(trimmedKey) ||
        trimmedKey.contains(':')) {
      throw ValidationError('Invalid HTTP header name: "$trimmedKey".');
    }
    if (containsControlCharacters(value)) {
      throw ValidationError(
        'Invalid control character in HTTP header "$trimmedKey".',
      );
    }
    result[trimmedKey] = value;
  }
  return result;
}

/// Returns whether [statusCode] is an HTTP redirect status.
bool isHttpRedirectStatus(int statusCode) =>
    statusCode == HttpStatus.movedPermanently ||
    statusCode == HttpStatus.found ||
    statusCode == HttpStatus.seeOther ||
    statusCode == HttpStatus.temporaryRedirect ||
    statusCode == HttpStatus.permanentRedirect;
