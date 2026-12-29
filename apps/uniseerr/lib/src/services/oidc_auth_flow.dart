import 'package:meta/meta.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/oidc_client.dart';
import '../config/uniseerr_config.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'auth_service.dart';

/// OIDC authorization start redirect and browser-binding cookie.
@immutable
final class OidcLoginRedirect {
  const OidcLoginRedirect({
    required this.authorizationUri,
    required this.browserBindingCookie,
  });

  final Uri authorizationUri;
  final String browserBindingCookie;
}

/// OIDC callback completion result containing issued session and target path.
@immutable
final class OidcCallbackResult {
  const OidcCallbackResult({
    required this.session,
    required this.redirectPath,
    required this.clearBrowserBindingCookie,
  });

  final IssuedSession session;
  final String redirectPath;
  final String clearBrowserBindingCookie;
}

/// Implements OIDC Authorization Code + PKCE S256 login initiation, callback
/// verification with browser-binding cookie anti-CSRF check, group enforcement,
/// and idempotent user provisioning.
final class OidcAuthFlow {
  OidcAuthFlow({
    required this.database,
    required this.config,
    required this.oidcClient,
    required this.oidcLoginRateLimiter,
    required this.oidcStateDuration,
    required this.clock,
    required this.defaultQuotaProvider,
    required this.shouldUseSecureCookies,
    required this.resolveClientIp,
    required this.extractCookie,
    required this.formatCookie,
    required this.generateRandomToken,
    required this.issueSession,
  });

  static const String bindingCookieName = 'uniseerr_oidc_binding';
  static const String callbackPath = '/api/v1/auth/oidc/callback';

  final UniseerrDatabase database;
  final UniseerrConfig config;
  final OidcClient? oidcClient;
  final BoundedRateLimiter oidcLoginRateLimiter;
  final Duration oidcStateDuration;
  final DateTime Function() clock;
  final int Function() defaultQuotaProvider;
  final bool Function(AuthRequestContext request) shouldUseSecureCookies;
  final String Function(AuthRequestContext request) resolveClientIp;
  final String? Function(AuthRequestContext request, String cookieName)
  extractCookie;
  final String Function({
    required String name,
    required String value,
    required String path,
    required int maxAgeSeconds,
    required bool secure,
  })
  formatCookie;
  final String Function(int byteCount) generateRandomToken;
  final IssuedSession Function(UserRecord user, AuthRequestContext request)
  issueSession;

  /// Starts an OIDC Authorization Code + PKCE S256 login flow with a
  /// SHA-256-bound `HttpOnly` browser cookie.
  Future<OidcLoginRedirect> startLogin({
    required AuthRequestContext request,
    String? redirectPath,
  }) async {
    final client = oidcClient;
    if (config.authMode != AuthMode.oidc ||
        !config.oidcConfigured ||
        client == null) {
      throw const ServiceUnavailableError(
        'OIDC authentication is not configured.',
      );
    }

    oidcLoginRateLimiter.check(resolveClientIp(request));

    final safeRedirect = _sanitizeRedirectPath(redirectPath);
    final pkce = OidcClient.generatePkcePair();
    final state = generateRandomToken(32);
    final nonce = generateRandomToken(24);
    final browserBinding = generateRandomToken(32);

    final now = clock().toUtc();
    database.auth.insertOidcAuthState(
      stateHash: sha256Hex(state),
      nonce: nonce,
      codeVerifier: pkce.codeVerifier,
      browserBindingHash: sha256Hex(browserBinding),
      redirectPath: safeRedirect,
      expiresAt: now.add(oidcStateDuration),
      now: now,
    );

    final redirectUri = _buildCallbackUri(request);
    final authorizationUri = await client.buildAuthorizationUrl(
      redirectUri: redirectUri,
      scopes: config.oidcScopes,
      state: state,
      nonce: nonce,
      codeChallenge: pkce.codeChallenge,
    );

    final bindingCookie = formatCookie(
      name: bindingCookieName,
      value: browserBinding,
      path: callbackPath,
      maxAgeSeconds: oidcStateDuration.inSeconds,
      secure: shouldUseSecureCookies(request),
    );

    return OidcLoginRedirect(
      authorizationUri: authorizationUri,
      browserBindingCookie: bindingCookie,
    );
  }

  /// Completes an OIDC callback after consuming the one-time flow state and
  /// verifying the `browser_binding` cookie in constant time.
  Future<OidcCallbackResult> handleCallback({
    required AuthRequestContext request,
    required String? code,
    required String? state,
    required String? error,
  }) async {
    final client = oidcClient;
    if (config.authMode != AuthMode.oidc ||
        !config.oidcConfigured ||
        client == null) {
      throw const ServiceUnavailableError(
        'OIDC authentication is not configured.',
      );
    }
    if (error != null && error.trim().isNotEmpty) {
      throw UnauthorizedError('OIDC provider returned error: ${error.trim()}');
    }
    if (code == null || code.trim().isEmpty) {
      throw const UnauthorizedError('Missing OIDC authorization code.');
    }
    if (state == null || state.trim().isEmpty) {
      throw const UnauthorizedError('Missing OIDC state parameter.');
    }

    final storedState = database.auth.consumeOidcAuthState(
      sha256Hex(state.trim()),
      now: clock(),
    );
    if (storedState == null) {
      throw const UnauthorizedError('Invalid or expired OIDC flow state.');
    }

    final bindingCookie = extractCookie(request, bindingCookieName);
    if (bindingCookie == null || bindingCookie.isEmpty) {
      throw const UnauthorizedError(
        'Missing OIDC browser binding cookie.',
        code: 'oidc_binding_missing',
      );
    }
    if (!constantTimeEqualsString(
      sha256Hex(bindingCookie),
      storedState.browserBindingHash,
    )) {
      throw const UnauthorizedError(
        'OIDC browser binding verification failed.',
        code: 'oidc_binding_mismatch',
      );
    }

    final redirectUri = _buildCallbackUri(request);
    final tokens = await client.exchangeCodeForTokens(
      code: code.trim(),
      redirectUri: redirectUri,
      codeVerifier: storedState.codeVerifier,
    );
    final claims = await client.verifyIdToken(
      idToken: tokens.idToken,
      expectedNonce: storedState.nonce,
      accessToken: tokens.accessToken,
    );

    final userGroups = claims.groups
        .map((group) => group.trim().toLowerCase())
        .where((group) => group.isNotEmpty)
        .toSet();
    if (config.oidcAllowedGroups.isNotEmpty &&
        userGroups.intersection(config.oidcAllowedGroups).isEmpty) {
      throw const ForbiddenError(
        'Your account is not a member of an authorized group.',
        code: 'oidc_group_denied',
      );
    }

    final hasAdminGroup =
        config.oidcAdminGroups.isNotEmpty &&
        userGroups.intersection(config.oidcAdminGroups).isNotEmpty;
    final hasAdultGroup =
        config.oidcAdultGroups.isNotEmpty &&
        userGroups.intersection(config.oidcAdultGroups).isNotEmpty;

    final user = _provisionOrUpdateUser(
      claims: claims,
      hasAdminGroup: hasAdminGroup,
      hasAdultGroup: hasAdultGroup,
    );

    final session = issueSession(user, request);
    final clearBinding = formatCookie(
      name: bindingCookieName,
      value: '',
      path: callbackPath,
      maxAgeSeconds: 0,
      secure: shouldUseSecureCookies(request),
    );

    return OidcCallbackResult(
      session: session,
      redirectPath: storedState.redirectPath,
      clearBrowserBindingCookie: clearBinding,
    );
  }

  UserRecord _provisionOrUpdateUser({
    required OidcClaims claims,
    required bool hasAdminGroup,
    required bool hasAdultGroup,
  }) {
    for (var attempt = 0; attempt < 3; attempt++) {
      final existing = database.users.getUserByOidcIdentity(
        issuer: claims.issuer,
        subject: claims.subject,
      );
      if (existing != null) {
        if (!existing.isActive) {
          throw const UnauthorizedError('Account is disabled.');
        }
        final nextRole = config.oidcAdminGroups.isNotEmpty
            ? (hasAdminGroup ? UserRole.admin : UserRole.user)
            : existing.role;
        final demotedToUser =
            existing.role == UserRole.admin && nextRole == UserRole.user;
        final nextAllowAdult = config.oidcAdultGroups.isNotEmpty
            ? hasAdultGroup
            : existing.allowAdult;
        return database.users.updateUser(
          existing.id,
          displayName: claims.displayName ?? existing.displayName,
          email: claims.email,
          role: nextRole,
          autoApprove: demotedToUser ? false : null,
          allowAdult: nextAllowAdult,
          now: clock(),
        );
      }

      try {
        final isFirstUser = database.users.countUsers() == 0;
        final desiredUsername = _allocateUniqueUsername(claims.username);
        if (isFirstUser && config.oidcAdminGroups.isEmpty) {
          return database.users.createInitialAdmin(
            username: desiredUsername,
            displayName: claims.displayName ?? claims.username,
            email: claims.email,
            allowAdult: config.oidcAdultGroups.isNotEmpty
                ? hasAdultGroup
                : false,
            oidcIssuer: claims.issuer,
            oidcSubject: claims.subject,
            now: clock(),
          );
        }
        return database.users.createUser(
          username: desiredUsername,
          displayName: claims.displayName ?? claims.username,
          email: claims.email,
          role: hasAdminGroup ? UserRole.admin : UserRole.user,
          autoApprove: hasAdminGroup,
          allowAdult: config.oidcAdultGroups.isNotEmpty ? hasAdultGroup : false,
          oidcIssuer: claims.issuer,
          oidcSubject: claims.subject,
          quotaLimit: defaultQuotaProvider(),
          now: clock(),
        );
      } on ConflictError {
        if (attempt == 2) {
          rethrow;
        }
      }
    }
    throw const ConflictError('Unable to provision OIDC user.');
  }

  String _allocateUniqueUsername(String baseUsername) {
    final candidate = baseUsername.trim().isEmpty
        ? 'user'
        : baseUsername.trim();
    if (database.users.getUserByUsername(candidate) == null) {
      return candidate;
    }
    for (var suffix = 2; suffix < 1000; suffix++) {
      final numbered = '$candidate-$suffix';
      if (database.users.getUserByUsername(numbered) == null) {
        return numbered;
      }
    }
    return '$candidate-${generateRandomToken(4)}';
  }

  String _buildCallbackUri(AuthRequestContext request) {
    final origin =
        config.publicBaseUrl ??
        extractRequestOrigin(
          requestUri: request.uri,
          directHost: request.remoteAddress,
          forwardedHostLines:
              request.headersAll['x-forwarded-host'] ?? const <String>[],
          forwardedProtocolLines:
              request.headersAll['x-forwarded-proto'] ?? const <String>[],
          policy: config.trustedProxies,
          publicBaseUrl: config.publicBaseUrl,
        );
    if (origin == null) {
      throw const ValidationError(
        'Unable to determine public callback origin for OIDC.',
      );
    }
    return '$origin$callbackPath';
  }

  static String _sanitizeRedirectPath(String? rawRedirect) {
    if (rawRedirect == null || rawRedirect.trim().isEmpty) {
      return '/';
    }
    final trimmed = rawRedirect.trim();
    if (!trimmed.startsWith('/') ||
        trimmed.startsWith('//') ||
        trimmed.contains(r'\') ||
        containsControlCharacters(trimmed)) {
      return '/';
    }
    return trimmed;
  }
}
