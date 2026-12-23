import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import 'dlsite_http.dart';
import 'dlsite_models.dart';

final RegExp _strictWorkCodePattern = RegExp(
  r'^(?:RJ|BJ|VJ)\d{6,8}$',
  caseSensitive: false,
);
final RegExp _embeddedWorkCodePattern = RegExp(
  r'\b([RBV]J\d{6,8})\b',
  caseSensitive: false,
);

/// Authenticated Play library. No public catalog requests.
class DLsitePurchaseService {
  DLsitePurchaseService(this._httpSession);

  static const String playSalesUrl =
      'https://play.dlsite.com/api/v3/content/sales';
  static const String playWorksUrl =
      'https://play.dlsite.com/api/v3/content/works';
  static const int _playBatchSize = 100;

  final DLsiteHttpSession _httpSession;

  /// Validates and normalizes a DLsite work code (`RJ`, `BJ`, or `VJ` + 6–8
  /// digits) to uppercase.
  static String normalizeWorkCode(String raw) {
    final candidate = raw.trim();
    if (!_strictWorkCodePattern.hasMatch(candidate)) {
      throw const ValidationError('Invalid DLsite work code.');
    }
    return candidate.toUpperCase();
  }

  /// Extracts a normalized work code embedded in [raw], or returns `null`.
  static String? tryExtractWorkCode(String raw) {
    final match = _embeddedWorkCodePattern.firstMatch(raw.trim());
    return match?.group(1)?.toUpperCase();
  }

  /// Verifies that [cookies] represent an active DLsite Play session and
  /// returns the number of purchased works visible in the account.
  Future<int> testSession({required List<DLsiteCookie> cookies}) async {
    final authorized = _httpSession.prepareAuthorizedCookies(cookies);
    final cookieJar = _httpSession.createCookieJar(authorized);
    final sales = await _fetchPurchasedSales(cookieJar);
    return sales.length;
  }

  /// Lists purchased works from the user's DLsite Play v3 library.
  Future<List<DLsitePurchasedWork>> listPurchasedWorks({
    required List<DLsiteCookie> cookies,
    DLsiteMediaCategory? category,
    String? query,
  }) async {
    final authorized = _httpSession.prepareAuthorizedCookies(cookies);
    final cookieJar = _httpSession.createCookieJar(authorized);
    final salesEntries = await _fetchPurchasedSales(cookieJar);
    if (salesEntries.isEmpty) {
      return const <DLsitePurchasedWork>[];
    }

    final purchaseDates = <String, String?>{
      for (final entry in salesEntries) entry.workCode: entry.purchaseDate,
    };
    final orderedCodes = <String>[
      for (final entry in salesEntries) entry.workCode,
    ];
    final worksByCode = await _fetchPlayWorksBatched(
      orderedCodes,
      purchaseDates,
      cookieJar,
    );

    for (final code in orderedCodes) {
      worksByCode.putIfAbsent(
        code,
        () => _placeholderPurchasedWork(code, purchaseDates[code]),
      );
    }
    final trimmedQuery = (query ?? '').trim();
    final loweredQuery = trimmedQuery.toLowerCase();
    final results = <DLsitePurchasedWork>[];
    for (final code in orderedCodes) {
      final work = worksByCode[code];
      if (work == null) {
        continue;
      }
      if (category != null && work.category != category) {
        continue;
      }
      if (loweredQuery.isNotEmpty) {
        final matches =
            work.workCode.toLowerCase().contains(loweredQuery) ||
            work.title.toLowerCase().contains(loweredQuery) ||
            (work.circle?.toLowerCase().contains(loweredQuery) ?? false);
        if (!matches) {
          continue;
        }
      }
      results.add(work);
    }
    return List<DLsitePurchasedWork>.unmodifiable(results);
  }

  Future<List<_SalesEntry>> _fetchPurchasedSales(
    DLsiteCookieJar cookieJar,
  ) async {
    final url = DLsiteHttpSession.validateDlsiteCookieUrl(playSalesUrl)
        .replace(queryParameters: const <String, String>{'last': '0'});
    final response = await _httpSession.sendWithOptionalProxyFallback(() {
      final request = http.Request('GET', url)
        ..followRedirects = false
        ..headers['referer'] = DLsiteHttpSession.playReferer;
      final cookieHeader = cookieJar.headerFor(url);
      if (cookieHeader != null) {
        request.headers['cookie'] = cookieHeader;
      }
      return request;
    });
    if (response.statusCode == 401 || response.statusCode == 403) {
      await _httpSession.discardStream(response.stream);
      throw const UnauthorizedError(
        'DLsite Play session is invalid or expired.',
      );
    }
    final bodyBytes = await _httpSession.readBoundedBytes(
      response,
      DLsiteHttpSession.maxHtmlPageBytes * 8,
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw UpstreamError(
        'DLsite Play sales endpoint returned HTTP ${response.statusCode}.',
      );
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bodyBytes));
    } on FormatException {
      throw const UpstreamError(
        'DLsite Play sales endpoint returned invalid JSON.',
      );
    }
    final rawItems = decoded is Map
        ? (decoded['works'] ?? decoded['sales'])
        : decoded;
    if (rawItems is! List) {
      return const <_SalesEntry>[];
    }

    final seen = <String>{};
    final entries = <_SalesEntry>[];
    for (final item in rawItems) {
      String? rawCode;
      String? purchaseDate;
      if (item is String) {
        rawCode = item;
      } else if (item is Map) {
        rawCode = (item['workno'] ?? item['product_id'] ?? item['id'])
            ?.toString();
        final rawDate =
            item['sales_date'] ??
            item['bought_date'] ??
            item['purchase_date'] ??
            item['purchased_at'];
        if (rawDate is String && rawDate.trim().isNotEmpty) {
          purchaseDate = rawDate.trim();
        }
      }
      if (rawCode == null) {
        continue;
      }
      final code = tryExtractWorkCode(rawCode);
      if (code != null && seen.add(code)) {
        entries.add(_SalesEntry(workCode: code, purchaseDate: purchaseDate));
      }
    }
    return entries;
  }

  Future<Map<String, DLsitePurchasedWork>> _fetchPlayWorksBatched(
    List<String> workCodes,
    Map<String, String?> purchaseDates,
    DLsiteCookieJar cookieJar,
  ) async {
    final hydrated = <String, DLsitePurchasedWork>{};
    final worksUri = DLsiteHttpSession.validateDlsiteCookieUrl(playWorksUrl);
    for (var start = 0; start < workCodes.length; start += _playBatchSize) {
      final end = min(start + _playBatchSize, workCodes.length);
      final chunk = workCodes.sublist(start, end);
      final response = await _httpSession.sendWithOptionalProxyFallback(() {
        final request = http.Request('POST', worksUri)
          ..followRedirects = false
          ..headers['content-type'] = 'application/json'
          ..headers['referer'] = DLsiteHttpSession.playReferer
          ..body = jsonEncode(chunk);
        final cookieHeader = cookieJar.headerFor(worksUri);
        if (cookieHeader != null) {
          request.headers['cookie'] = cookieHeader;
        }
        return request;
      });
      if (response.statusCode == 401 || response.statusCode == 403) {
        await _httpSession.discardStream(response.stream);
        throw const UnauthorizedError(
          'DLsite Play session expired while hydrating purchased works.',
        );
      }
      final bodyBytes = await _httpSession.readBoundedBytes(
        response,
        DLsiteHttpSession.maxHtmlPageBytes * 8,
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        continue;
      }
      final Object? decoded;
      try {
        decoded = jsonDecode(utf8.decode(bodyBytes));
      } on FormatException {
        continue;
      }
      final rawWorks = decoded is Map ? decoded['works'] : decoded;
      if (rawWorks is! List) {
        continue;
      }
      for (final item in rawWorks) {
        if (item is! Map) {
          continue;
        }
        final work = _buildPurchasedWorkFromPlayJson(item, purchaseDates);
        if (work != null) {
          hydrated[work.workCode] = work;
        }
      }
    }
    return hydrated;
  }

  DLsitePurchasedWork? _buildPurchasedWorkFromPlayJson(
    Map<Object?, Object?> item,
    Map<String, String?> purchaseDates,
  ) {
    final rawCode = (item['workno'] ?? item['product_id'] ?? item['id'])
        ?.toString();
    if (rawCode == null) {
      return null;
    }
    final workCode = tryExtractWorkCode(rawCode);
    if (workCode == null) {
      return null;
    }
    final title = _pickLocalizedText(item['name']) ?? workCode;
    final maker = item['maker'];
    final circle = maker is Map
        ? _pickLocalizedText(maker['name'])
        : _pickLocalizedText(item['maker_name']);
    final workFiles = item['work_files'];
    final rawCover = workFiles is Map ? workFiles['main'] : null;
    final rawWorkType = item['work_type']?.toString().trim();
    final workType = rawWorkType != null && rawWorkType.isNotEmpty
        ? rawWorkType.toUpperCase()
        : null;
    final site = dlsiteSiteForWorkCode(workCode);
    return DLsitePurchasedWork(
      workCode: workCode,
      title: title,
      circle: circle,
      category: classifyWorkType(workType),
      workType: workType,
      coverUrl: DLsiteHttpSession.normalizeCoverUrl(rawCover),
      purchaseDate: purchaseDates[workCode],
      isPlayCompatible: true,
      productUrl:
          'https://www.dlsite.com/$site/work/=/product_id/$workCode.html',
    );
  }
}

final class _SalesEntry {
  const _SalesEntry({required this.workCode, this.purchaseDate});

  final String workCode;
  final String? purchaseDate;
}

DLsitePurchasedWork _placeholderPurchasedWork(
  String workCode,
  String? purchaseDate,
) {
  final site = dlsiteSiteForWorkCode(workCode);
  return DLsitePurchasedWork(
    workCode: workCode,
    title: workCode,
    category: DLsiteMediaCategory.other,
    purchaseDate: purchaseDate,
    isPlayCompatible: false,
    productUrl: 'https://www.dlsite.com/$site/work/=/product_id/$workCode.html',
  );
}

String? _pickLocalizedText(Object? raw) {
  if (raw is String) {
    final cleaned = raw.trim();
    return cleaned.isEmpty ? null : cleaned;
  }
  if (raw is Map) {
    for (final locale in const <String>[
      'en_US',
      'ja_JP',
      'zh_TW',
      'zh_CN',
      'ko_KR',
    ]) {
      final candidate = raw[locale];
      if (candidate is String && candidate.trim().isNotEmpty) {
        return candidate.trim();
      }
    }
    for (final value in raw.values) {
      if (value is String && value.trim().isNotEmpty) {
        return value.trim();
      }
    }
  }
  return null;
}
