import 'dart:math';

import '../../errors/domain_errors.dart';
import '../../fulfillment/fulfillment_models.dart';
import '../../security/url_policy.dart';
import '../storage/arr_records.dart';

/// Active fulfillment request statuses shared by Inkarr and Phonarr.
const Set<String> activeFulfillmentStatuses = <String>{
  'queued',
  'downloading',
  'importing',
  'processing',
};

final Random _requestIdRandom = Random.secure();

/// Generates a random Fulfillment Protocol v1 request identifier (`req_<24 hex>`).
String generateFulfillmentRequestId() {
  final bytes = List<int>.generate(12, (_) => _requestIdRandom.nextInt(256));
  return 'req_${bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join()}';
}

/// Validates and normalizes an optional public HTTP(S) canonical URL.
String? sanitizePublicCanonicalUrl(String? rawUrl) {
  if (rawUrl == null || rawUrl.trim().isEmpty) {
    return null;
  }
  return validateStrictPublicHttpUrl(rawUrl)?.toString();
}

/// Extracts the HTTP(S) host from [rawUrl], or returns `null` when invalid.
String? extractSourceHost(String? rawUrl) {
  if (rawUrl == null || rawUrl.trim().isEmpty) {
    return null;
  }
  final uri = Uri.tryParse(rawUrl.trim());
  final scheme = uri?.scheme.toLowerCase();
  if (uri == null ||
      (scheme != 'http' && scheme != 'https') ||
      uri.host.isEmpty) {
    return null;
  }
  return uri.host;
}

/// Extracts a normalized work code from [request]'s external ID, source URL,
/// or title.
String? extractRequestWorkCode(FulfillmentRequestPayload request) =>
    extractWorkCode(request.externalId) ??
    extractWorkCode(request.sourceUrl ?? '') ??
    extractWorkCode(request.title);

/// Builds ordered search queries for cross-extension request resolution.
List<String> buildResolutionQueries(
  FulfillmentRequestPayload request,
  String? workCode,
) => <String>[
  ?workCode,
  if (request.title.trim().isNotEmpty &&
      (workCode == null ||
          request.title.trim().toLowerCase() != workCode.toLowerCase()))
    request.title.trim(),
  if (workCode == null &&
      request.title.trim().isEmpty &&
      request.externalId.trim().isNotEmpty)
    request.externalId.trim(),
];

/// Matches the first catalog item in [items] whose work code or normalized
/// title matches [request].
FulfillmentCatalogItem? matchCatalogItem(
  List<FulfillmentCatalogItem> items, {
  required FulfillmentRequestPayload request,
  required String? workCode,
}) {
  final normalizedTitle = normalizeMatchTitle(request.title);
  for (final item in items) {
    if (workCode != null &&
        (item.externalId.trim().toUpperCase() == workCode ||
            extractWorkCode(item.externalId) == workCode ||
            extractWorkCode(item.title) == workCode)) {
      return item;
    }
    if (normalizedTitle.isNotEmpty &&
        normalizeMatchTitle(item.title) == normalizedTitle) {
      return item;
    }
  }
  return null;
}

/// Matches the best Prowlarr release candidate for [requestTitle] / [workCode].
FulfillmentReleaseCandidate? matchReleaseCandidate(
  List<FulfillmentReleaseCandidate> candidates, {
  required String requestTitle,
  required String? workCode,
}) {
  if (workCode != null) {
    final pattern = RegExp(
      '(?<![A-Za-z0-9])${RegExp.escape(workCode)}(?![A-Za-z0-9])',
      caseSensitive: false,
    );
    for (final candidate in candidates) {
      if (pattern.hasMatch(candidate.title)) {
        return candidate;
      }
    }
    return null;
  }
  final normalizedTitle = normalizeMatchTitle(requestTitle);
  if (normalizedTitle.isEmpty) {
    return null;
  }
  for (final candidate in candidates) {
    if (normalizeMatchTitle(candidate.title) == normalizedTitle) {
      return candidate;
    }
  }
  if (normalizedTitle.length < 3) {
    return null;
  }
  final titleTokens = normalizedTitle
      .split(' ')
      .where((token) => token.isNotEmpty)
      .toList(growable: false);
  if (titleTokens.isEmpty) {
    return null;
  }
  for (final candidate in candidates) {
    final candidateTokens = normalizeMatchTitle(candidate.title)
        .split(' ')
        .toSet();
    if (titleTokens.every(candidateTokens.contains)) {
      return candidate;
    }
  }
  return null;
}

/// Lowercases and collapses non-alphanumeric / non-CJK runs into single spaces.
String normalizeMatchTitle(String raw) => raw
    .toLowerCase()
    .replaceAll(RegExp(r'[^a-z0-9\u3040-\u30ff\u4e00-\u9faf]+'), ' ')
    .trim();

/// Returns a copy of [error] with its message replaced by [safeMessage],
/// preserving concrete subtype and `code`/`retryAfter`.
DomainError withRedactedDomainErrorMessage(
  DomainError error,
  String safeMessage,
) => switch (error) {
  ValidationError() => ValidationError(safeMessage, code: error.code),
  UnauthorizedError() => UnauthorizedError(safeMessage, code: error.code),
  ForbiddenError() => ForbiddenError(safeMessage, code: error.code),
  NotFoundError() => NotFoundError(safeMessage, code: error.code),
  ConflictError() => ConflictError(safeMessage, code: error.code),
  UnsupportedMediaTypeError() => UnsupportedMediaTypeError(
    safeMessage,
    code: error.code,
  ),
  RateLimitError() => RateLimitError(
    safeMessage,
    code: error.code,
    retryAfter: error.retryAfter,
  ),
  ServiceUnavailableError() => ServiceUnavailableError(
    safeMessage,
    code: error.code,
  ),
  UpstreamError() => UpstreamError(safeMessage, code: error.code),
};
