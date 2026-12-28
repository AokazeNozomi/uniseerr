import 'dart:io';

import '../errors/domain_errors.dart';

final RegExp _digitsOnly = RegExp(r'^\d+$');
final RegExp _whitespacePattern = RegExp(r'\s');
final RegExp _numericHostLabel = RegExp(r'^(?:0[xX][0-9a-fA-F]+|\d+)$');
final RegExp _hostLabelPattern = RegExp(
  r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$',
);
const List<String> _reservedInternalDomains = <String>[
  'localhost',
  'local',
  'internal',
  'home.arpa',
];

/// Returns `true` if [input] contains any ASCII control character (`< 0x20` or
/// `0x7F`).
bool containsControlCharacters(String input) {
  for (var index = 0; index < input.length; index++) {
    final codeUnit = input.codeUnitAt(index);
    if (codeUnit < 0x20 || codeUnit == 0x7f) {
      return true;
    }
  }
  return false;
}

/// Extracts the raw authority slice between `://` and the first `/`, `?`, or
/// `#`. Returns `null` if the URL does not contain `://`.
String? extractRawAuthority(String rawUrl) {
  final schemeSeparator = rawUrl.indexOf('://');
  if (schemeSeparator < 0) {
    return null;
  }
  final start = schemeSeparator + 3;
  var end = rawUrl.length;
  for (final delimiter in const <String>['/', '?', '#']) {
    final index = rawUrl.indexOf(delimiter, start);
    if (index >= 0 && index < end) {
      end = index;
    }
  }
  return rawUrl.substring(start, end);
}

/// Validates and parses an explicit optional port in [rawAuthority].
/// Returns `(null, false)` if malformed.
(int?, bool) parseOptionalAuthorityPort(String rawAuthority) {
  final hostPort = rawAuthority;
  if (hostPort.startsWith('[')) {
    final closeBracket = hostPort.indexOf(']');
    if (closeBracket < 0) {
      return (null, false);
    }
    final remainder = hostPort.substring(closeBracket + 1);
    if (remainder.isEmpty) {
      return (null, true);
    }
    if (!remainder.startsWith(':')) {
      return (null, false);
    }
    final portText = remainder.substring(1);
    if (portText.isEmpty || !_digitsOnly.hasMatch(portText)) {
      return (null, false);
    }
    final port = int.tryParse(portText);
    if (port == null || port < 1 || port > 65535) {
      return (null, false);
    }
    return (port, true);
  }

  final colonIndex = hostPort.indexOf(':');
  if (colonIndex < 0) {
    return (null, true);
  }
  if (hostPort.indexOf(':', colonIndex + 1) >= 0) {
    // Unbracketed IPv6 literal is malformed in a URL authority.
    return (null, false);
  }
  final portText = hostPort.substring(colonIndex + 1);
  if (portText.isEmpty || !_digitsOnly.hasMatch(portText)) {
    return (null, false);
  }
  final port = int.tryParse(portText);
  if (port == null || port < 1 || port > 65535) {
    return (null, false);
  }
  return (port, true);
}

/// Returns `true` when [domain] is single-label or matches a reserved internal
/// domain (`localhost`, `.local`, `.internal`, `.home.arpa`).
bool isReservedOrSingleLabelDomain(String domain) {
  var normalized = domain.trim().toLowerCase();
  while (normalized.endsWith('.')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  if (normalized.isEmpty) {
    return true;
  }
  for (final reserved in _reservedInternalDomains) {
    if (normalized == reserved || normalized.endsWith('.$reserved')) {
      return true;
    }
  }
  return !normalized.contains('.');
}

/// Returns `true` when [domain] is a syntactically valid multi-label public
/// domain name outside reserved internal suffixes.
bool isValidPublicDomainName(String domain) {
  if (domain.length > 253 ||
      domain.startsWith('.') ||
      domain.endsWith('.') ||
      domain.contains('..')) {
    return false;
  }
  if (parseIpAddress(domain) != null || _isAllNumericHost(domain)) {
    return false;
  }
  final labels = domain.split('.');
  if (labels.length < 2) {
    return false;
  }
  if (!labels.every(_hostLabelPattern.hasMatch)) {
    return false;
  }
  if (_numericHostLabel.hasMatch(labels.last)) {
    return false;
  }
  return !isReservedOrSingleLabelDomain(domain);
}

/// Validates that [rawUrl] is a strictly formed public HTTP(S) URL whose host
/// is either a globally routable IP literal or a multi-label non-reserved
/// domain name.
///
/// Rejects everything blocked by [validatePublicHttpUrl] plus single-label
/// hostnames and reserved internal domains (`localhost`, `local`, `internal`,
/// `home.arpa`, and subdomains thereof).
Uri? validateStrictPublicHttpUrl(String rawUrl, {bool httpsOnly = false}) {
  final validated = validatePublicHttpUrl(rawUrl, httpsOnly: httpsOnly);
  if (validated == null) {
    return null;
  }
  final ipAddress = parseIpAddress(validated.host);
  if (ipAddress != null) {
    return isPublicIpAddress(ipAddress) ? validated : null;
  }
  if (isReservedOrSingleLabelDomain(validated.host)) {
    return null;
  }
  return validated;
}

/// Validates and normalizes a non-empty host allowlist preserving input order.
///
/// Rejects empty lists, blank entries, bare `*` wildcards, malformed wildcard
/// patterns, trailing/leading dots, control characters, whitespace, path
/// separators, ports, zone identifiers, single-label names, reserved internal
/// domains, and non-public IP literals. Accepts exact domains, `*.example.com`
/// subdomain patterns, and bracketed or unbracketed public IPv4/IPv6 literals.
List<String> normalizeAllowedHosts(List<String> rawHosts) {
  if (rawHosts.isEmpty) {
    throw const ValidationError('allowedHosts must not be empty.');
  }

  final normalized = <String>[];
  final seen = <String>{};
  for (final rawHost in rawHosts) {
    final candidate = _normalizeAllowedHostEntry(rawHost);
    if (seen.add(candidate)) {
      normalized.add(candidate);
    }
  }
  return List<String>.unmodifiable(normalized);
}

/// Canonicalizes a host allowlist (trimmed, lowercase, trailing dot removed,
/// deduplicated, sorted), skipping blank entries while rejecting bare `*`,
/// malformed wildcards, single-label/reserved domains, and non-public IP
/// literals.
List<String> canonicalizeAllowedHosts(Iterable<String> rawHosts) {
  final unique = <String>{};
  for (final rawHost in rawHosts) {
    if (rawHost.trim().isEmpty) {
      continue;
    }
    unique.add(_normalizeAllowedHostEntry(rawHost));
  }
  final sorted = unique.toList(growable: false)..sort();
  return List<String>.unmodifiable(sorted);
}

String _normalizeAllowedHostEntry(String rawEntry) {
  var entry = rawEntry.trim().toLowerCase();
  if (entry.isEmpty ||
      _whitespacePattern.hasMatch(entry) ||
      containsControlCharacters(entry) ||
      entry.contains('/') ||
      entry.contains(r'\') ||
      entry.contains('@') ||
      entry.contains('%')) {
    throw ValidationError('Invalid allowedHosts entry: "$rawEntry".');
  }

  // Parse IP literals (including bracketed/unbracketed IPv6) before rejecting
  // ':' so public IPv6 literals are allowed while host:port and [ipv6]:port
  // entries are still rejected.
  final directIp = parseIpAddress(entry);
  if (directIp != null) {
    if (!isPublicIpAddress(directIp)) {
      throw ValidationError(
        'Non-public IP literal is forbidden in allowedHosts: "$rawEntry".',
      );
    }
    return _canonicalizeIpAddress(directIp);
  }

  if (entry.contains(':')) {
    throw ValidationError('Invalid allowedHosts entry: "$rawEntry".');
  }
  final hadTrailingDot = entry.endsWith('.');
  if (hadTrailingDot) {
    entry = entry.substring(0, entry.length - 1);
  }
  if (entry.isEmpty || entry == '*') {
    throw const ValidationError(
      'Bare wildcard "*" is forbidden in allowedHosts.',
    );
  }
  if (hadTrailingDot &&
      (parseIpAddress(entry) != null || _isAllNumericHost(entry))) {
    throw ValidationError('Invalid allowedHosts entry: "$rawEntry".');
  }

  if (entry.startsWith('*.')) {
    final baseDomain = entry.substring(2);
    if (baseDomain.isEmpty ||
        baseDomain.contains('*') ||
        parseIpAddress(baseDomain) != null ||
        _isAllNumericHost(baseDomain) ||
        !isValidPublicDomainName(baseDomain)) {
      throw ValidationError('Invalid wildcard host pattern: "$rawEntry".');
    }
    return '*.$baseDomain';
  }

  if (entry.contains('*')) {
    throw ValidationError('Invalid wildcard host pattern: "$rawEntry".');
  }
  if (!isValidPublicDomainName(entry)) {
    throw ValidationError('Invalid host entry in allowedHosts: "$rawEntry".');
  }
  return entry;
}

/// Returns `true` when [host] is explicitly allowed by [allowedHosts].
///
/// Supports exact matches, public IPv4/IPv6 literals, and `*.example.com`
/// subdomain wildcards. Never matches bare `*`, sibling suffix spoofs like
/// `notexample.com`, or IP literals against wildcard patterns.
bool isHostAllowedByPatterns(String host, List<String> allowedHosts) {
  if (allowedHosts.isEmpty) {
    return false;
  }

  var normalizedHost = host.trim().toLowerCase();
  if (normalizedHost.isEmpty ||
      containsControlCharacters(normalizedHost) ||
      _whitespacePattern.hasMatch(normalizedHost) ||
      normalizedHost.contains('%')) {
    return false;
  }
  if (normalizedHost.endsWith('.') && !normalizedHost.contains(':')) {
    normalizedHost = normalizedHost.substring(0, normalizedHost.length - 1);
  }
  if (normalizedHost.isEmpty || normalizedHost.contains('..')) {
    return false;
  }
  final hostIp = parseIpAddress(normalizedHost);
  if (hostIp != null || _isAllNumericHost(normalizedHost)) {
    if (hostIp == null) {
      return false;
    }
    final canonicalHostIp = unwrapIpv4MappedAddress(hostIp);
    return allowedHosts.any((rawEntry) {
      var entry = rawEntry.trim().toLowerCase();
      if (entry.endsWith('.') && !entry.contains(':')) {
        entry = entry.substring(0, entry.length - 1);
      }
      if (entry.isEmpty ||
          entry == '*' ||
          entry.startsWith('*.') ||
          entry.contains('%')) {
        return false;
      }
      final entryIp = parseIpAddress(entry);
      return entryIp != null &&
          unwrapIpv4MappedAddress(entryIp) == canonicalHostIp;
    });
  }

  for (final rawEntry in allowedHosts) {
    var entry = rawEntry.trim().toLowerCase();
    if (entry.endsWith('.') && !entry.contains(':')) {
      entry = entry.substring(0, entry.length - 1);
    }
    if (entry.isEmpty || entry == '*' || entry.contains('..')) {
      continue;
    }
    if (entry.startsWith('*.')) {
      final suffixDomain = entry.substring(2);
      if (suffixDomain.isEmpty ||
          suffixDomain.contains('*') ||
          parseIpAddress(suffixDomain) != null ||
          _isAllNumericHost(suffixDomain)) {
        continue;
      }
      if (normalizedHost.endsWith('.$suffixDomain') &&
          normalizedHost.length > suffixDomain.length + 1) {
        return true;
      }
      continue;
    }
    if (entry.contains('*')) {
      continue;
    }
    if (normalizedHost == entry) {
      return true;
    }
  }
  return false;
}

/// Parses an IPv4 or IPv6 literal (stripping optional square brackets and IPv6
/// zone identifier).
InternetAddress? parseIpAddress(String raw) {
  var candidate = raw.trim();
  if (candidate.isEmpty) {
    return null;
  }
  if (candidate.startsWith('[')) {
    if (!candidate.endsWith(']')) {
      return null;
    }
    candidate = candidate.substring(1, candidate.length - 1);
  }
  final zoneIndex = candidate.indexOf('%');
  if (zoneIndex >= 0) {
    candidate = candidate.substring(0, zoneIndex);
  }
  if (candidate.isEmpty) {
    return null;
  }
  return InternetAddress.tryParse(candidate);
}

/// Unwraps IPv4-mapped IPv6 addresses (`::ffff:x.x.x.x`) into their IPv4
/// equivalent. Returns [address] unchanged otherwise.
InternetAddress unwrapIpv4MappedAddress(InternetAddress address) {
  if (address.type != InternetAddressType.IPv6) {
    return address;
  }
  final bytes = address.rawAddress;
  if (bytes.length != 16) {
    return address;
  }
  var isMappedPrefix = true;
  for (var index = 0; index < 10; index++) {
    if (bytes[index] != 0) {
      isMappedPrefix = false;
      break;
    }
  }
  if (isMappedPrefix && bytes[10] == 0xff && bytes[11] == 0xff) {
    return InternetAddress.fromRawAddress(bytes.sublist(12, 16));
  }
  return address;
}

String _canonicalizeIpAddress(InternetAddress address) =>
    InternetAddress.fromRawAddress(unwrapIpv4MappedAddress(address).rawAddress)
        .address
        .toLowerCase();

bool _isAllNumericHost(String host) {
  final labels = host.split('.');
  if (labels.isEmpty) {
    return false;
  }
  return labels.every(_numericHostLabel.hasMatch);
}

/// Validates and normalizes an HTTP(S) origin (`scheme://host[:port]`).
///
/// Rejects control characters, backslashes, whitespace, userinfo (`user:pass@`),
/// invalid ports, malformed IPv6 brackets, and non-HTTP(S) schemes. Lowercases
/// scheme and host, re-brackets IPv6 literals, and strips default ports (`:80`
/// for `http`, `:443` for `https`). Returns `null` on any invalid input.
String? normalizeOrigin(String rawUrl) {
  final parsed = _parseStrictHttpUri(rawUrl);
  if (parsed == null) {
    return null;
  }
  final (uri, port) = parsed;
  final scheme = uri.scheme;
  final host = uri.host;
  final formattedHost = host.contains(':') ? '[$host]' : host;
  final isDefaultPort =
      port == null ||
      (scheme == 'http' && port == 80) ||
      (scheme == 'https' && port == 443);
  final portSegment = isDefaultPort ? '' : ':$port';
  return '$scheme://$formattedHost$portSegment';
}

/// Validates that [rawUrl] is a strictly formed public HTTP(S) URL.
///
/// Rejects control characters, backslashes, whitespace, userinfo, invalid ports,
/// non-HTTP(S) schemes (and `http` when [httpsOnly] is `true`), non-public IP
/// literals, shorthand numeric IPv4 literals, and hosts outside [allowedHosts]
/// when provided. Returns `null` if validation fails.
Uri? validatePublicHttpUrl(
  String rawUrl, {
  bool httpsOnly = false,
  Set<String>? allowedHosts,
  bool exactHostOnly = false,
}) {
  final parsed = _parseStrictHttpUri(rawUrl);
  if (parsed == null) {
    return null;
  }
  final (uri, port) = parsed;
  if (httpsOnly && uri.scheme != 'https') {
    return null;
  }

  final host = uri.host;
  final ipAddress = parseIpAddress(host);
  if (ipAddress != null) {
    if (!isPublicIpAddress(ipAddress)) {
      return null;
    }
  } else if (_isAllNumericHost(host)) {
    // Reject shorthand decimal, octal, or hexadecimal IPv4 encodings.
    return null;
  }

  if (allowedHosts != null) {
    if (allowedHosts.isEmpty) {
      return null;
    }
    final unwrappedHostIp = ipAddress == null
        ? null
        : unwrapIpv4MappedAddress(ipAddress);
    final matched = allowedHosts.any((rawEntry) {
      final entry = rawEntry.trim().toLowerCase();
      final normalizedEntry = entry.endsWith('.') && !entry.contains(':')
          ? entry.substring(0, entry.length - 1)
          : entry;
      if (normalizedEntry.isEmpty ||
          normalizedEntry.startsWith('.') ||
          normalizedEntry.endsWith('.') ||
          normalizedEntry.contains('..') ||
          normalizedEntry.contains('%')) {
        return false;
      }
      if (unwrappedHostIp != null) {
        final entryIp = parseIpAddress(normalizedEntry);
        return entryIp != null &&
            unwrapIpv4MappedAddress(entryIp) == unwrappedHostIp;
      }
      if (exactHostOnly) {
        return host == normalizedEntry;
      }
      return host == normalizedEntry || host.endsWith('.$normalizedEntry');
    });
    if (!matched) {
      return null;
    }
  }

  return uri.replace(scheme: uri.scheme, host: host, port: port);
}

(Uri, int?)? _parseStrictHttpUri(String rawUrl) {
  if (rawUrl.isEmpty ||
      containsControlCharacters(rawUrl) ||
      rawUrl.contains(r'\') ||
      _whitespacePattern.hasMatch(rawUrl)) {
    return null;
  }
  final rawAuthority = extractRawAuthority(rawUrl);
  if (rawAuthority == null ||
      rawAuthority.isEmpty ||
      rawAuthority.contains('@')) {
    return null;
  }
  final (port, portValid) = parseOptionalAuthorityPort(rawAuthority);
  if (!portValid) {
    return null;
  }
  final uri = Uri.tryParse(rawUrl);
  if (uri == null || !uri.hasScheme || !uri.hasAuthority) {
    return null;
  }
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') {
    return null;
  }
  if (uri.userInfo.isNotEmpty || uri.host.isEmpty) {
    return null;
  }
  var host = uri.host.toLowerCase();
  if (host.contains(':')) {
    final parsedIpv6 = InternetAddress.tryParse(host);
    if (parsedIpv6 == null || parsedIpv6.type != InternetAddressType.IPv6) {
      return null;
    }
  } else {
    if (host.endsWith('.')) {
      host = host.substring(0, host.length - 1);
    }
    if (host.isEmpty ||
        host.startsWith('.') ||
        host.endsWith('.') ||
        host.contains('..')) {
      return null;
    }
  }
  return (uri.replace(scheme: scheme, host: host), port);
}

/// Returns `true` only if [address] is a globally routable public unicast IP
/// address.
///
/// Unwraps IPv4-mapped IPv6 addresses (`::ffff:x.x.x.x`) before evaluation and
/// rejects loopback, RFC1918, link-local, CGNAT/Tailscale (`100.64.0.0/10`),
/// unspecified (`0.0.0.0/8`, `::`), IPv4-compatible (`::/96`), unique-local
/// IPv6 (`fc00::/7`), site-local (`fec0::/10`), multicast, reserved/broadcast,
/// documentation, benchmarking, Teredo, 6to4, and NAT64 prefixes.
bool isPublicIpAddress(InternetAddress address) {
  final normalized = unwrapIpv4MappedAddress(address);
  final bytes = normalized.rawAddress;

  if (normalized.type == InternetAddressType.IPv4 && bytes.length == 4) {
    final a = bytes[0];
    final b = bytes[1];
    final c = bytes[2];

    if (a == 0) return false; // 0.0.0.0/8
    if (a == 10) return false; // 10.0.0.0/8
    if (a == 100 && b >= 64 && b <= 127) return false; // 100.64.0.0/10
    if (a == 127) return false; // 127.0.0.0/8
    if (a == 169 && b == 254) return false; // 169.254.0.0/16
    if (a == 172 && b >= 16 && b <= 31) return false; // 172.16.0.0/12
    if (a == 192 && b == 0 && c == 0) return false; // 192.0.0.0/24
    if (a == 192 && b == 0 && c == 2) return false; // 192.0.2.0/24
    if (a == 192 && b == 168) return false; // 192.168.0.0/16
    if (a == 198 && (b == 18 || b == 19)) return false; // 198.18.0.0/15
    if (a == 198 && b == 51 && c == 100) return false; // 198.51.100.0/24
    if (a == 203 && b == 0 && c == 113) return false; // 203.0.113.0/24
    if (a >= 224) return false; // 224.0.0.0/4 multicast + 240.0.0.0/4 reserved
    return true;
  }

  if (normalized.type == InternetAddressType.IPv6 && bytes.length == 16) {
    // ::/96 (unspecified ::, loopback ::1, IPv4-compatible ::x.x.x.x)
    var isZero96Prefix = true;
    for (var index = 0; index < 12; index++) {
      if (bytes[index] != 0) {
        isZero96Prefix = false;
        break;
      }
    }
    if (isZero96Prefix) return false;

    // 100::/64 (discard-only)
    if (bytes[0] == 0x01 &&
        bytes[1] == 0x00 &&
        bytes[2] == 0x00 &&
        bytes[3] == 0x00 &&
        bytes[4] == 0x00 &&
        bytes[5] == 0x00 &&
        bytes[6] == 0x00 &&
        bytes[7] == 0x00) {
      return false;
    }

    // 64:ff9b::/96 (NAT64 well-known prefix)
    if (bytes[0] == 0x00 &&
        bytes[1] == 0x64 &&
        bytes[2] == 0xff &&
        bytes[3] == 0x9b &&
        bytes[4] == 0x00 &&
        bytes[5] == 0x00 &&
        bytes[6] == 0x00 &&
        bytes[7] == 0x00 &&
        bytes[8] == 0x00 &&
        bytes[9] == 0x00 &&
        bytes[10] == 0x00 &&
        bytes[11] == 0x00) {
      return false;
    }

    // 64:ff9b:1::/48 (RFC 8215 local-use NAT64)
    if (bytes[0] == 0x00 &&
        bytes[1] == 0x64 &&
        bytes[2] == 0xff &&
        bytes[3] == 0x9b &&
        bytes[4] == 0x00 &&
        bytes[5] == 0x01) {
      return false;
    }

    // 2001:0000::/32 (Teredo)
    if (bytes[0] == 0x20 &&
        bytes[1] == 0x01 &&
        bytes[2] == 0x00 &&
        bytes[3] == 0x00) {
      return false;
    }

    // 2001:2::/48 (benchmarking)
    if (bytes[0] == 0x20 &&
        bytes[1] == 0x01 &&
        bytes[2] == 0x00 &&
        bytes[3] == 0x02 &&
        bytes[4] == 0x00 &&
        bytes[5] == 0x00) {
      return false;
    }

    // 2001:10::/28 (ORCHID) and 2001:20::/28 (ORCHIDv2)
    if (bytes[0] == 0x20 &&
        bytes[1] == 0x01 &&
        bytes[2] == 0x00 &&
        ((bytes[3] & 0xf0) == 0x10 || (bytes[3] & 0xf0) == 0x20)) {
      return false;
    }

    // 2001:db8::/32 (documentation)
    if (bytes[0] == 0x20 &&
        bytes[1] == 0x01 &&
        bytes[2] == 0x0d &&
        bytes[3] == 0xb8) {
      return false;
    }

    // 2002::/16 (6to4)
    if (bytes[0] == 0x20 && bytes[1] == 0x02) return false;

    // 3fff::/20 (RFC 9637 documentation)
    if (bytes[0] == 0x3f && bytes[1] == 0xff && (bytes[2] & 0xf0) == 0x00) {
      return false;
    }

    // fc00::/7 (unique-local IPv6)
    if ((bytes[0] & 0xfe) == 0xfc) return false;

    // fe80::/10 (link-local)
    if (bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80) return false;

    // fec0::/10 (deprecated site-local)
    if (bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0xc0) return false;

    // ff00::/8 (multicast)
    if (bytes[0] == 0xff) return false;

    return true;
  }

  return false;
}
