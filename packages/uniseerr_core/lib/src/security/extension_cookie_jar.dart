import 'dart:io';

import 'package:meta/meta.dart';

import 'url_policy.dart';

@immutable
final class _StoredCookie {
  const _StoredCookie({
    required this.value,
    required this.secure,
    this.expiresAt,
  });

  final String value;
  final bool secure;
  final DateTime? expiresAt;
}

/// Host- and optional allowlisted-domain-scoped in-memory cookie jar isolated
/// to a single extension instance.
final class ExtensionCookieJar {
  ExtensionCookieJar({Iterable<String>? allowedHosts})
    : _allowedHosts = allowedHosts
          ?.map((host) => host.trim().toLowerCase())
          .where((host) => host.isNotEmpty)
          .toSet();

  static const int maxHosts = 64;
  static const int maxCookiesPerHost = 64;
  static const int maxCookieValueBytes = 4096;
  static const int maxCookieAgeSeconds = 10 * 365 * 24 * 60 * 60;
  static const Set<String> _blockedTwoLabelPublicSuffixes = <String>{
    'co.jp',
    'ne.jp',
    'or.jp',
    'ac.jp',
    'go.jp',
    'co.uk',
    'org.uk',
    'com.au',
    'com.br',
    'com.cn',
    'com.tw',
    'com.hk',
    'co.kr',
  };

  final Set<String>? _allowedHosts;
  final Map<String, Map<String, _StoredCookie>> _cookiesByHost =
      <String, Map<String, _StoredCookie>>{};
  final Map<String, Map<String, _StoredCookie>> _domainCookiesByDomain =
      <String, Map<String, _StoredCookie>>{};

  void _purgeExpiredForHost(
    Map<String, _StoredCookie> cookies,
    DateTime effectiveNow,
  ) {
    cookies.removeWhere((_, stored) {
      final expiresAt = stored.expiresAt;
      return expiresAt != null && !expiresAt.isAfter(effectiveNow);
    });
  }

  void _purgeExpiredBuckets(
    Map<String, Map<String, _StoredCookie>> buckets,
    DateTime effectiveNow,
  ) {
    final emptyKeys = <String>[];
    for (final entry in buckets.entries) {
      _purgeExpiredForHost(entry.value, effectiveNow);
      if (entry.value.isEmpty) {
        emptyKeys.add(entry.key);
      }
    }
    for (final key in emptyKeys) {
      buckets.remove(key);
    }
  }

  void _collectValidCookies(
    Map<String, Map<String, _StoredCookie>> buckets,
    String key, {
    required bool isHttps,
    required DateTime effectiveNow,
    required Map<String, String> target,
  }) {
    final cookies = buckets[key];
    if (cookies == null || cookies.isEmpty) {
      return;
    }
    final expiredNames = <String>[];
    for (final entry in cookies.entries) {
      final expiresAt = entry.value.expiresAt;
      if (expiresAt != null && !expiresAt.isAfter(effectiveNow)) {
        expiredNames.add(entry.key);
        continue;
      }
      if (entry.value.secure && !isHttps) {
        continue;
      }
      target[entry.key] = entry.value.value;
    }
    for (final name in expiredNames) {
      cookies.remove(name);
    }
    if (cookies.isEmpty) {
      buckets.remove(key);
    }
  }

  void _removeCookie(
    Map<String, Map<String, _StoredCookie>> buckets,
    String key,
    String name,
  ) {
    final existing = buckets[key];
    existing?.remove(name);
    if (existing != null && existing.isEmpty) {
      buckets.remove(key);
    }
  }

  void _storeCookie(
    Map<String, Map<String, _StoredCookie>> buckets,
    String key,
    String name,
    _StoredCookie stored,
    DateTime effectiveNow,
  ) {
    final bucket = buckets[key];
    if (bucket == null) {
      if (buckets.length >= maxHosts) {
        _purgeExpiredBuckets(buckets, effectiveNow);
        if (buckets.length >= maxHosts) {
          buckets.remove(buckets.keys.first);
        }
      }
      buckets[key] = <String, _StoredCookie>{name: stored};
      return;
    }
    if (!bucket.containsKey(name) && bucket.length >= maxCookiesPerHost) {
      _purgeExpiredForHost(bucket, effectiveNow);
      if (bucket.length >= maxCookiesPerHost) {
        bucket.remove(bucket.keys.first);
      }
    }
    bucket[name] = stored;
  }

  String? _validateDomainAttribute(String rawDomain, String normalizedHost) {
    var cookieDomain = rawDomain.trim().toLowerCase();
    if (cookieDomain.startsWith('.')) {
      cookieDomain = cookieDomain.substring(1);
    }
    if (cookieDomain.isEmpty ||
        cookieDomain.startsWith('.') ||
        cookieDomain.endsWith('.') ||
        containsControlCharacters(cookieDomain) ||
        InternetAddress.tryParse(cookieDomain) != null) {
      return null;
    }
    if (cookieDomain.startsWith('[') &&
        cookieDomain.endsWith(']') &&
        InternetAddress.tryParse(
              cookieDomain.substring(1, cookieDomain.length - 1),
            ) !=
            null) {
      return null;
    }
    final labels = cookieDomain.split('.');
    if (labels.length < 2 ||
        labels.any((label) => label.isEmpty) ||
        _blockedTwoLabelPublicSuffixes.contains(cookieDomain)) {
      return null;
    }
    if (normalizedHost != cookieDomain &&
        !normalizedHost.endsWith('.$cookieDomain')) {
      return null;
    }
    return cookieDomain;
  }

  /// Returns an unmodifiable map of valid, non-expired cookies for [host],
  /// matching [headerForHost] expiry and `secure` flag semantics.
  ///
  /// When configured with `allowedHosts`, matching domain cookies are ordered
  /// from broadest to most specific and host-only cookies override them.
  Map<String, String> cookiesForHost(
    String host, {
    bool isHttps = false,
    DateTime? now,
  }) {
    final normalizedHost = host.trim().toLowerCase();
    if (_allowedHosts != null && !_allowedHosts.contains(normalizedHost)) {
      return const <String, String>{};
    }
    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final result = <String, String>{};
    if (_allowedHosts != null && _domainCookiesByDomain.isNotEmpty) {
      final matchingDomains =
          _domainCookiesByDomain.keys
              .where(
                (domain) =>
                    normalizedHost == domain ||
                    normalizedHost.endsWith('.$domain'),
              )
              .toList()
            ..sort((a, b) => a.length.compareTo(b.length));
      for (final domain in matchingDomains) {
        _collectValidCookies(
          _domainCookiesByDomain,
          domain,
          isHttps: isHttps,
          effectiveNow: effectiveNow,
          target: result,
        );
      }
    }
    _collectValidCookies(
      _cookiesByHost,
      normalizedHost,
      isHttps: isHttps,
      effectiveNow: effectiveNow,
      target: result,
    );
    if (result.isEmpty) {
      return const <String, String>{};
    }
    return Map<String, String>.unmodifiable(result);
  }

  /// Returns a `Cookie` header value for [host], or `null` when empty.
  String? headerForHost(String host, {bool isHttps = false, DateTime? now}) {
    final cookies = cookiesForHost(host, isHttps: isHttps, now: now);
    if (cookies.isEmpty) {
      return null;
    }
    return cookies.entries
        .map((entry) => '${entry.key}=${entry.value}')
        .join('; ');
  }

  /// Stores cookies from `Set-Cookie` headers under [host], or under a
  /// validated matching `Domain=` attribute when `allowedHosts` is set.
  void recordSetCookies(
    String host,
    Iterable<String> setCookieValues, {
    DateTime? now,
  }) {
    final normalizedHost = host.trim().toLowerCase();
    if (normalizedHost.isEmpty || containsControlCharacters(normalizedHost)) {
      return;
    }
    if (_allowedHosts != null && !_allowedHosts.contains(normalizedHost)) {
      return;
    }
    final effectiveNow = (now ?? DateTime.now()).toUtc();
    for (final rawHeader in setCookieValues) {
      if (containsControlCharacters(rawHeader)) {
        continue;
      }
      final segments = rawHeader.split(';');
      final pair = segments.first.trim();
      final equalsIndex = pair.indexOf('=');
      if (equalsIndex <= 0) {
        continue;
      }
      final name = pair.substring(0, equalsIndex).trim();
      final value = pair.substring(equalsIndex + 1).trim();
      final lowerName = name.toLowerCase();
      if (name.isEmpty ||
          name.contains(' ') ||
          name.contains('\t') ||
          name.contains(';') ||
          containsControlCharacters(name) ||
          containsControlCharacters(value) ||
          lowerName == 'expires' ||
          lowerName == 'max-age' ||
          lowerName == 'domain' ||
          lowerName == 'path' ||
          lowerName == 'samesite' ||
          lowerName == 'secure' ||
          lowerName == 'httponly' ||
          value.length > maxCookieValueBytes) {
        continue;
      }
      var isSecure = false;
      DateTime? expiresFromAttribute;
      int? maxAgeSeconds;
      String? rawDomain;
      for (var index = 1; index < segments.length; index++) {
        final attribute = segments[index].trim();
        final attrEquals = attribute.indexOf('=');
        if (attrEquals < 0) {
          if (attribute.toLowerCase() == 'secure') {
            isSecure = true;
          }
          continue;
        }
        final attrName = attribute
            .substring(0, attrEquals)
            .trim()
            .toLowerCase();
        final attrValue = attribute.substring(attrEquals + 1).trim();
        if (attrName == 'max-age') {
          final parsedMaxAge = int.tryParse(attrValue);
          if (parsedMaxAge != null) {
            maxAgeSeconds = parsedMaxAge;
          }
        } else if (attrName == 'expires') {
          try {
            expiresFromAttribute = HttpDate.parse(attrValue).toUtc();
          } on FormatException {
            // Ignore malformed Expires attributes per RFC 6265.
          } on HttpException {
            // Ignore malformed Expires attributes per RFC 6265.
          }
        } else if (_allowedHosts != null && attrName == 'domain') {
          rawDomain = attrValue;
        }
      }
      final Map<String, Map<String, _StoredCookie>> targetBuckets;
      final String targetKey;
      if (_allowedHosts != null && rawDomain != null) {
        final cookieDomain = _validateDomainAttribute(
          rawDomain,
          normalizedHost,
        );
        if (cookieDomain == null) {
          continue;
        }
        targetBuckets = _domainCookiesByDomain;
        targetKey = cookieDomain;
      } else {
        targetBuckets = _cookiesByHost;
        targetKey = normalizedHost;
      }
      DateTime? expiresAt;
      if (maxAgeSeconds != null) {
        if (maxAgeSeconds <= 0) {
          expiresAt = effectiveNow;
        } else {
          final clampedSeconds = maxAgeSeconds > maxCookieAgeSeconds
              ? maxCookieAgeSeconds
              : maxAgeSeconds;
          expiresAt = effectiveNow.add(Duration(seconds: clampedSeconds));
        }
      } else {
        expiresAt = expiresFromAttribute;
      }
      if (expiresAt != null && !expiresAt.isAfter(effectiveNow)) {
        _removeCookie(targetBuckets, targetKey, name);
        continue;
      }
      final stored = _StoredCookie(
        value: value,
        secure: isSecure,
        expiresAt: expiresAt,
      );
      _storeCookie(targetBuckets, targetKey, name, stored, effectiveNow);
    }
  }

  /// Removes all cookies stored for this extension.
  void clear() {
    _cookiesByHost.clear();
    _domainCookiesByDomain.clear();
  }
}
