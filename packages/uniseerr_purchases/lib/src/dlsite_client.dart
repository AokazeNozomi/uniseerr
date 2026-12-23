import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import 'dlsite_downloader.dart';
import 'dlsite_http.dart';
import 'dlsite_models.dart';
import 'dlsite_purchases.dart';

/// Trusted DLsite Play sessions and standard purchased archives.
///
/// Strictly enforces HTTPS + `dlsite.com` / `*.dlsite.com` validation before
/// sending session cookies, strips user session cookies when following
/// redirects to external CDNs (forwarding only verified CloudFront signed
/// `Set-Cookie` headers to verified CDN hosts or explicit matching `Domain`
/// attributes), and contains zero DRM circumvention or tile descrambling code.
class DLsitePurchaseClient {
  factory DLsitePurchaseClient({
    required http.Client httpClient,
    http.Client? jpProxyClient,
    SecretRedactor? secretRedactor,
    DateTime Function()? clock,
    int maxDownloadBytes = defaultMaxDownloadBytes,
  }) {
    final session = DLsiteHttpSession(
      httpClient: httpClient,
      jpProxyClient: jpProxyClient,
      secretRedactor: secretRedactor,
      clock: clock,
      maxDownloadBytes: maxDownloadBytes,
    );
    return DLsitePurchaseClient._(
      httpClient: httpClient,
      jpProxyClient: jpProxyClient,
      maxDownloadBytes: maxDownloadBytes,
      purchaseService: DLsitePurchaseService(session),
      downloadService: DLsiteDownloadService(session),
    );
  }

  DLsitePurchaseClient._({
    required this.httpClient,
    required this.jpProxyClient,
    required this.maxDownloadBytes,
    required this._purchaseService,
    required this._downloadService,
  });

  static const String playSalesUrl = DLsitePurchaseService.playSalesUrl;
  static const String playWorksUrl = DLsitePurchaseService.playWorksUrl;
  static const String playDownloadTokenUrl =
      DLsiteDownloadService.playDownloadTokenUrl;
  static const String playReferer = DLsiteHttpSession.playReferer;
  static const int defaultMaxDownloadBytes =
      DLsiteHttpSession.defaultMaxDownloadBytes;
  static const int maxHtmlPageBytes = DLsiteHttpSession.maxHtmlPageBytes;
  static const int maxArchiveVolumes = DLsiteDownloadService.maxArchiveVolumes;
  static const int maxRedirects = DLsiteHttpSession.maxRedirects;

  final http.Client httpClient;
  final http.Client? jpProxyClient;
  final int maxDownloadBytes;
  final DLsitePurchaseService _purchaseService;
  final DLsiteDownloadService _downloadService;

  /// Validates and normalizes a DLsite work code (`RJ`, `BJ`, or `VJ` + 6–8
  /// digits) to uppercase.
  ///
  /// Throws [ValidationError] on traversal attempts, trailing characters, or
  /// malformed codes.
  static String normalizeWorkCode(String raw) =>
      DLsitePurchaseService.normalizeWorkCode(raw);

  /// Validates that [rawUrl] is an HTTPS URL hosted on `dlsite.com` or a
  /// subdomain of `dlsite.com`.
  ///
  /// Throws [ForbiddenError] if validation fails.
  static Uri validateDlsiteCookieUrl(String rawUrl) =>
      DLsiteHttpSession.validateDlsiteCookieUrl(rawUrl);

  /// Verifies that [cookies] represent an active DLsite Play session and
  /// returns the number of purchased works visible in the account.
  Future<int> testSession({required List<DLsiteCookie> cookies}) =>
      _purchaseService.testSession(cookies: cookies);

  /// Lists purchased works from the user's DLsite Play v3 library.
  ///
  /// Missing Play entries retain their work codes without disclosing purchases to extensions.
  Future<List<DLsitePurchasedWork>> listPurchasedWorks({
    required List<DLsiteCookie> cookies,
    DLsiteMediaCategory? category,
    String? query,
  }) => _purchaseService.listPurchasedWorks(
    cookies: cookies,
    category: category,
    query: query,
  );

  /// Resolves a standard download plan (master archive volumes or unencrypted
  /// Play `ziptree.json` file entries) for a purchased [workCode].
  ///
  /// Strictly rejects non-`https://` or non-`dlsite.com` download URLs before
  /// forwarding cookies.
  Future<DLsiteDownloadPlan> resolveDownloadPlan({
    required String workCode,
    required List<DLsiteCookie> cookies,
  }) => _downloadService.resolveDownloadPlan(
    workCode: workCode,
    cookies: cookies,
  );

  /// Streams [url] into [destination] while enforcing [maxBytes] (defaulting to
  /// [maxDownloadBytes]).
  ///
  /// Requires [url] to start on `https://*.dlsite.com`. On redirects:
  /// - Hops within `dlsite.com` / `*.dlsite.com` retain session cookies and
  ///   capture any `Set-Cookie` headers issued by `dlsite.com`.
  /// - Hops leaving `dlsite.com` to a verified public `https://` CDN host
  ///   strip all DLsite session cookies and forward **only** CloudFront signed
  ///   `Set-Cookie` headers to verified CDN hosts (`dlsite.com`,
  ///   `*.dlsite.com`, `*.cloudfront.net`, or explicit matching `Domain`
  ///   attribute).
  Future<int> downloadFileToPath({
    required Uri url,
    required File destination,
    required List<DLsiteCookie> cookies,
    int? maxBytes,
  }) => _downloadService.downloadFileToPath(
    url: url,
    destination: destination,
    cookies: cookies,
    maxBytes: maxBytes,
  );
}
