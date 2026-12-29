import '../../security/url_policy.dart';

/// Returns `true` when [sourceHost] matches any declared pattern in
/// [allowedHosts] using strict DNS label boundary semantics.
///
/// Both sides are normalized to lowercase with trailing dots stripped.
/// Wildcard patterns (`*.example.com`) delegate to [isHostAllowedByPatterns]
/// so they match only strict subdomains and never widen to the apex domain.
/// Non-wildcard entries strip an optional leading `www.` on both sides before
/// requiring an exact match or strict dot-boundary subdomain match
/// (`source == allowed || source.endsWith('.$allowed')`), rejecting sibling
/// suffix spoofs such as `notdlsite.com` matching `dlsite.com`.
bool matchesAllowedExtensionHost(String sourceHost, List<String> allowedHosts) {
  if (allowedHosts.isEmpty) {
    return false;
  }
  final normalizedSource = _normalizeDnsHost(sourceHost);
  if (normalizedSource == null) {
    return false;
  }
  final sourceWithoutWww = _stripLeadingWww(normalizedSource);
  final sourceIsIp = parseIpAddress(normalizedSource) != null;

  for (final rawAllowed in allowedHosts) {
    final trimmedAllowed = rawAllowed.trim().toLowerCase();
    if (trimmedAllowed.isEmpty || trimmedAllowed == '*') {
      continue;
    }
    if (trimmedAllowed.startsWith('*.')) {
      if (trimmedAllowed.contains('..')) {
        continue;
      }
      var base = trimmedAllowed.substring(2);
      while (base.endsWith('.')) {
        base = base.substring(0, base.length - 1);
      }
      if (!isValidPublicDomainName(base)) {
        continue;
      }
      if (isHostAllowedByPatterns(normalizedSource, <String>['*.$base'])) {
        return true;
      }
      continue;
    }
    if (trimmedAllowed.contains('*')) {
      continue;
    }
    final normalizedAllowed = _normalizeDnsHost(trimmedAllowed);
    if (normalizedAllowed == null) {
      continue;
    }
    final allowedIsIp = parseIpAddress(normalizedAllowed) != null;
    if (sourceIsIp || allowedIsIp) {
      if (sourceIsIp &&
          allowedIsIp &&
          unwrapIpv4MappedAddress(parseIpAddress(normalizedSource)!) ==
              unwrapIpv4MappedAddress(parseIpAddress(normalizedAllowed)!)) {
        return true;
      }
      continue;
    }
    final allowedWithoutWww = _stripLeadingWww(normalizedAllowed);
    if (!isValidPublicDomainName(normalizedAllowed) ||
        !isValidPublicDomainName(allowedWithoutWww)) {
      continue;
    }
    if (sourceWithoutWww == allowedWithoutWww ||
        sourceWithoutWww.endsWith('.$allowedWithoutWww')) {
      return true;
    }
  }
  return false;
}

String? _normalizeDnsHost(String rawHost) {
  var host = rawHost.trim().toLowerCase();
  if (host.isEmpty ||
      containsControlCharacters(host) ||
      host.contains('%') ||
      host.contains('/') ||
      host.contains(r'\') ||
      host.contains('@') ||
      host.contains(' ') ||
      host.contains('\t')) {
    return null;
  }
  if (!host.contains(':')) {
    if (host.contains('..')) {
      return null;
    }
    while (host.endsWith('.')) {
      host = host.substring(0, host.length - 1);
    }
  }
  return host.isEmpty ? null : host;
}

String _stripLeadingWww(String host) {
  if (host.startsWith('www.') && host.indexOf('.', 4) != -1) {
    return host.substring(4);
  }
  return host;
}
