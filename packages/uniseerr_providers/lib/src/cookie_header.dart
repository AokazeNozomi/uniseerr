import 'package:http/http.dart' as http;
import 'package:uniseerr_core/uniseerr_core.dart';

/// Minimum length required before an individual cookie value is added to
/// secret-echo detection and log redaction.
const int minIndividualCookieSecretLength = 8;

final RegExp _httpTokenPattern = RegExp(r"^[A-Za-z0-9!#$%&'*+.^_`|~-]+$");
final RegExp _nextCookiePairPattern = RegExp(
  r"^[ \t]*[A-Za-z0-9!#$%&'*+.^_`|~-]+=",
);
final RegExp _expiresWeekdayPrefixPattern = RegExp(
  r';[ \t]*expires[ \t]*=[ \t]*(?:mon|tue|wed|thu|fri|sat|sun|[a-z]+day)[ \t]*$',
  caseSensitive: false,
);

/// Returns `true` when [value] matches an RFC 9110 HTTP token.
bool isValidHttpToken(String value) => _httpTokenPattern.hasMatch(value);

/// Parses a semicolon-separated HTTP `Cookie` header into ordered
/// `name -> value` pairs.
///
/// When [strict] is `true` (default), rejects empty input, control characters,
/// malformed segments without `=`, empty or non-token cookie names, and empty
/// results with [ValidationError]. When [strict] is `false`, returns valid
/// pairs and skips malformed segments.
Map<String, String> parseCookieHeaderPairs(String raw, {bool strict = true}) {
  if (raw.trim().isEmpty || containsControlCharacters(raw)) {
    if (strict) {
      throw const ValidationError('Invalid cookie header value.');
    }
    return <String, String>{};
  }
  final pairs = <String, String>{};
  for (final part in raw.split(';')) {
    final trimmed = part.trim();
    if (trimmed.isEmpty) continue;
    final separator = trimmed.indexOf('=');
    if (separator <= 0) {
      if (strict) {
        throw ValidationError('Malformed cookie header pair: "$trimmed".');
      }
      continue;
    }
    final name = trimmed.substring(0, separator).trim();
    final value = trimmed.substring(separator + 1).trim();
    if (name.isEmpty || !isValidHttpToken(name)) {
      if (strict) {
        throw ValidationError('Invalid cookie name: "$name".');
      }
      continue;
    }
    if (containsControlCharacters(value)) {
      if (strict) {
        throw const ValidationError(
          'Cookie value contains control characters.',
        );
      }
      continue;
    }
    pairs[name] = value;
  }
  if (strict && pairs.isEmpty) {
    throw const ValidationError(
      'Cookie header must contain at least one pair.',
    );
  }
  return pairs;
}

/// Formats ordered cookie `name -> value` pairs into an HTTP `Cookie` header.
String formatCookiePairs(Map<String, String> pairs) =>
    pairs.entries.map((entry) => '${entry.key}=${entry.value}').join('; ');

/// Removes all case-insensitive `Cookie` headers from [headers] and returns
/// their combined semicolon-separated value, or `null` if none were present.
String? popCookieHeader(Map<String, String> headers) {
  final values = <String>[];
  headers.removeWhere((key, value) {
    if (key.toLowerCase() == 'cookie') {
      if (value.trim().isNotEmpty) {
        values.add(value);
      }
      return true;
    }
    return false;
  });
  return values.isEmpty ? null : values.join('; ');
}

/// Splits a comma-joined HTTP `Set-Cookie` header value into individual cookie
/// strings without breaking quoted values or comma-containing `Expires=` dates.
List<String> splitSetCookieHeader(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    return const <String>[];
  }
  final result = <String>[];
  var start = 0;
  var inQuotes = false;
  var escaped = false;
  for (var index = 0; index < trimmed.length; index++) {
    final code = trimmed.codeUnitAt(index);
    if (inQuotes) {
      if (escaped) {
        escaped = false;
      } else if (code == 0x5c /* \ */ ) {
        escaped = true;
      } else if (code == 0x22 /* " */ ) {
        inQuotes = false;
      }
      continue;
    }
    if (code == 0x22 /* " */ ) {
      inQuotes = true;
      continue;
    }
    if (code != 0x2c /* , */ ) {
      continue;
    }
    final beforeComma = trimmed.substring(start, index);
    if (_expiresWeekdayPrefixPattern.hasMatch(beforeComma)) {
      continue;
    }
    final afterComma = trimmed.substring(index + 1);
    if (_nextCookiePairPattern.hasMatch(afterComma)) {
      final candidate = beforeComma.trim();
      if (candidate.isNotEmpty) {
        result.add(candidate);
      }
      start = index + 1;
    }
  }
  final tail = trimmed.substring(start).trim();
  if (tail.isNotEmpty) {
    result.add(tail);
  }
  return result;
}

/// Extracts individual `Set-Cookie` headers from [streamed], preserving raw
/// multi-value headers when available and safely splitting comma-joined headers
/// for non-[MultiHeaderStreamedResponse] clients.
List<String> extractSetCookieHeaders(http.StreamedResponse streamed) {
  if (streamed is MultiHeaderStreamedResponse) {
    final rawValues = <String>[];
    for (final entry in streamed.rawHeaders.entries) {
      if (entry.key.toLowerCase() == 'set-cookie') {
        rawValues.addAll(entry.value);
      }
    }
    if (rawValues.isNotEmpty) {
      return rawValues;
    }
  }
  final values = <String>[];
  for (final entry in streamed.headers.entries) {
    if (entry.key.toLowerCase() == 'set-cookie' && entry.value.isNotEmpty) {
      values.addAll(splitSetCookieHeader(entry.value));
    }
  }
  return values;
}
