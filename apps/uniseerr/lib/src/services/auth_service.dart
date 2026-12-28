import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'package:meta/meta.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/oidc_client.dart';
import '../config/uniseerr_config.dart';
import '../domain/adult_policy.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'portal_serializers.dart';

/// Transport-neutral HTTP request snapshot consumed by [AuthService].
@immutable
final class AuthRequestContext {
  AuthRequestContext({
    required this.uri,
    Map<String, List<String>> headersAll = const <String, List<String>>{},
    this.remoteAddress,
    Map<String, String>? queryParameters,
  }) : headersAll = _mergeHeaders(headersAll),
       queryParameters = Map<String, String>.unmodifiable(
         queryParameters ?? uri.queryParameters,
       );

  final Uri uri;
  final Map<String, List<String>> headersAll;
  final String? remoteAddress;
  final Map<String, String> queryParameters;

  static Map<String, List<String>> _mergeHeaders(
    Map<String, List<String>> rawHeaders,
  ) {
    final merged = <String, List<String>>{};
    for (final entry in rawHeaders.entries) {
      final key = entry.key.toLowerCase();
      merged.putIfAbsent(key, () => <String>[]).addAll(entry.value);
    }
    return Map<String, List<String>>.unmodifiable(<String, List<String>>{
      for (final entry in merged.entries)
        entry.key: List<String>.unmodifiable(entry.value),
    });
  }
}

/// Authenticated caller context resolved strictly from API key, trusted
/// reverse-proxy header, or session cookie.
@immutable
final class AuthContext {
  const AuthContext({
    required this.user,
    required this.authMethod,
    required this.serverAllowAdult,
    required this.effectiveAllowAdult,
    this.sessionTokenHash,
  });

  final UserRecord user;
  final String authMethod;
  final bool serverAllowAdult;
  final bool effectiveAllowAdult;
  final String? sessionTokenHash;

  bool get isAdmin => user.role == UserRole.admin;
}

/// Session token issuance result containing the raw cookie value and expiration.
@immutable
final class IssuedSession {
  const IssuedSession({
    required this.user,
    required this.sessionCookie,
    required this.effectiveAllowAdult,
  });

  final UserRecord user;
  final String sessionCookie;
  final bool effectiveAllowAdult;
}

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

/// Handles multi-user authentication, RBAC, Argon2id local credentials, OIDC
/// PKCE with browser-binding cookies, fail-closed `AUTH_MODE=external` proxy
/// trust, per-user API keys, and authoritative `AdultPolicy` evaluation.
class AuthService {
  AuthService({
    required this.database,
    required this.config,
    PasswordHasher? passwordHasher,
    BoundedRateLimiter? loginRateLimiter,
    BoundedRateLimiter? oidcLoginRateLimiter,
    this.maxFailedUserAttempts = 5,
    this.oidcClient,
    this.allowLocalFallback = false,
    this.sessionDuration = const Duration(days: 7),
    this.oidcStateDuration = const Duration(minutes: 10),
    SecretRedactor? redactor,
    DateTime Function()? clock,
    @visibleForTesting this.beforeCreateExternalUser,
  }) : passwordHasher = passwordHasher ?? Argon2FfiHasher(),
       loginRateLimiter =
           loginRateLimiter ??
           BoundedRateLimiter(
             maxRequests: 10,
             window: const Duration(minutes: 5),
             normalizeIpKeys: true,
             clock: clock,
           ),
       oidcLoginRateLimiter =
           oidcLoginRateLimiter ??
           BoundedRateLimiter(
             maxRequests: 10,
             window: const Duration(minutes: 5),
             normalizeIpKeys: true,
             clock: clock,
           ),
       redactor = redactor ?? SecretRedactor(),
       _clock = clock ?? DateTime.now;

  static const String sessionCookieName = 'uniseerr_session';
  static const String oidcBindingCookieName = 'uniseerr_oidc_binding';
  static const String oidcCallbackPath = '/api/v1/auth/oidc/callback';
  static const int minimumPasswordLength = 10;

  static const Set<String> _forbiddenQueryAuthParams = <String>{
    'api_key',
    'apikey',
    'token',
    'access_token',
  };

  static final Random _random = Random.secure();

  final UniseerrDatabase database;
  final UniseerrConfig config;
  final PasswordHasher passwordHasher;
  final BoundedRateLimiter loginRateLimiter;
  final BoundedRateLimiter oidcLoginRateLimiter;
  final int maxFailedUserAttempts;
  final OidcClient? oidcClient;
  final bool allowLocalFallback;
  final Duration sessionDuration;
  final Duration oidcStateDuration;
  final SecretRedactor redactor;
  final DateTime Function() _clock;
  final LinkedHashMap<String, Queue<DateTime>> _userLoginAttempts =
      LinkedHashMap<String, Queue<DateTime>>();
  @visibleForTesting
  final void Function(String username, int attempt)? beforeCreateExternalUser;

  /// Reads the configured default weekly request quota.
  int get defaultQuota => PortalSerializers.readDefaultQuota(database);

  /// Formats the JSON response envelope returned by local setup/login.
  Map<String, Object?> buildSessionPayload(
    IssuedSession issued, {
    int? quotaUsed,
  }) => <String, Object?>{
    'user': PortalSerializers.userProfile(
      issued.user,
      quotaUsed: quotaUsed ?? countUserQuotaUsed(issued.user),
      defaultQuota: defaultQuota,
    ),
    'effectiveAllowAdult': issued.effectiveAllowAdult,
  };

  /// Computes `effectiveAllowAdult` strictly via [AdultPolicy].
  bool computeEffectiveAllowAdult(UserRecord user) {
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      database,
      config,
    );
    return AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: user.allowAdult,
    );
  }

  /// Resolves the authenticated caller for [request], returning `null` when no
  /// credentials are provided.
  ///
  /// Throws [UnauthorizedError] (never falling back to session cookies) when:
  /// - Query-string authentication parameters are supplied.
  /// - `X-Api-Key` or `Authorization: Bearer` headers are present and invalid.
  AuthContext? resolveOptionalAuth(AuthRequestContext request) {
    for (final key in request.queryParameters.keys) {
      if (_forbiddenQueryAuthParams.contains(key.toLowerCase())) {
        throw const UnauthorizedError(
          'API keys and tokens are not accepted in query parameters.',
          code: 'query_auth_forbidden',
        );
      }
    }

    final machineKey = _extractMachineApiKey(request);
    if (machineKey != null) {
      return _authenticateApiKey(machineKey);
    }

    if (config.authMode == AuthMode.external) {
      return _authenticateExternalProxy(request);
    }

    final sessionToken = _extractCookie(request, sessionCookieName);
    if (sessionToken == null || sessionToken.isEmpty) {
      return null;
    }
    final tokenHash = sha256Hex(sessionToken);
    final session = database.getSession(tokenHash, now: _clock());
    if (session == null) {
      return null;
    }
    final user = database.getUserById(session.userId);
    if (user == null || !user.isActive) {
      database.deleteSession(tokenHash);
      return null;
    }
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      database,
      config,
    );
    return AuthContext(
      user: user,
      authMethod: 'session',
      serverAllowAdult: serverAllowAdult,
      effectiveAllowAdult: AdultPolicy.effectiveAllowAdult(
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: user.allowAdult,
      ),
      sessionTokenHash: tokenHash,
    );
  }

  /// Requires an authenticated caller for [request] or throws
  /// [UnauthorizedError].
  AuthContext requireAuth(AuthRequestContext request) {
    final context = resolveOptionalAuth(request);
    if (context == null) {
      throw const UnauthorizedError('Authentication required.');
    }
    return context;
  }

  /// Requires an authenticated administrator caller or throws
  /// [UnauthorizedError]/[ForbiddenError].
  AuthContext requireAdmin(AuthRequestContext request) {
    final context = requireAuth(request);
    if (!context.isAdmin) {
      throw const ForbiddenError('Administrator privileges required.');
    }
    return context;
  }

  /// Requires an authenticated interactive browser session (session cookie or
  /// trusted reverse-proxy header), rejecting machine API keys with `403`.
  AuthContext requireInteractiveAuth(
    AuthRequestContext request, {
    String? message,
  }) {
    final context = requireAuth(request);
    if (context.authMethod == 'api_key') {
      throw ForbiddenError(
        message ??
            'API key management requires an interactive browser session.',
        code: 'interactive_auth_required',
      );
    }
    return context;
  }

  /// Returns the status envelope consumed by `AuthGate.tsx`.
  Map<String, Object?> buildAuthStatus(AuthRequestContext request) {
    AuthContext? context;
    try {
      context = resolveOptionalAuth(request);
    } on UnauthorizedError {
      context = null;
    }
    final initialized = database.countUsers() > 0;
    final oidcEnabled =
        config.authMode == AuthMode.oidc &&
        config.oidcConfigured &&
        oidcClient != null;
    final defaultQuota = PortalSerializers.readDefaultQuota(database);
    final user = context?.user;
    final quotaUsed = user != null ? countUserQuotaUsed(user) : null;
    return <String, Object?>{
      'initialized': initialized,
      'authMode': config.authMode.wireValue,
      'authenticated': context != null,
      'oidcEnabled': oidcEnabled,
      'oidcProviderName': config.oidcProviderName,
      'oidcAutoLogin': config.oidcAutoLogin,
      'allowLocalFallback': allowLocalFallback,
      'user': user != null
          ? PortalSerializers.userProfile(
              user,
              quotaUsed: quotaUsed,
              defaultQuota: defaultQuota,
            )
          : null,
      'effectiveAllowAdult': context?.effectiveAllowAdult ?? false,
    };
  }

  /// Counts quota events consumed by [user] inside their rolling window.
  int countUserQuotaUsed(UserRecord user) {
    final cutoff = _clock().toUtc().subtract(
      Duration(days: user.quotaWindowDays),
    );
    return database.countQuotaEventsSince(user.id, cutoff);
  }

  /// Atomically creates the initial administrator account during first-run
  /// setup and returns an active session cookie.
  Future<IssuedSession> setupInitialAdmin({
    required AuthRequestContext request,
    required String username,
    required String password,
    String? displayName,
    String? email,
  }) async {
    if (config.authMode == AuthMode.external) {
      throw const ForbiddenError(
        'Initial local setup is disabled when AUTH_MODE=external.',
      );
    }
    if (config.authMode == AuthMode.oidc && !allowLocalFallback) {
      throw const ForbiddenError(
        'Initial local setup is disabled in OIDC mode.',
      );
    }
    _enforcePasswordPolicy(password);
    if (database.countUsers() > 0) {
      throw const ConflictError(
        'Initial administrator account has already been created.',
        code: 'setup_already_completed',
      );
    }
    final passwordHash = await passwordHasher.hash(password);
    final user = database.createInitialAdmin(
      username: username,
      displayName: (displayName == null || displayName.trim().isEmpty)
          ? username.trim()
          : displayName.trim(),
      email: email,
      passwordHash: passwordHash,
      allowAdult: false,
      now: _clock(),
    );
    return _issueSession(user, request);
  }

  /// Authenticates a local username/password account using Argon2id and
  /// rate-limiting with constant-cost dummy verification on unknown accounts.
  Future<IssuedSession> loginLocal({
    required AuthRequestContext request,
    required String username,
    required String password,
  }) async {
    if (config.authMode == AuthMode.external) {
      throw const ForbiddenError(
        'Local password login is disabled when AUTH_MODE=external.',
      );
    }
    if (config.authMode == AuthMode.oidc && !allowLocalFallback) {
      throw const ForbiddenError(
        'Local password login is disabled in OIDC mode.',
      );
    }

    final clientIp = _resolveClientIp(request);
    final normalizedUsername = username.trim().toLowerCase();
    final throttleKey = '${normalizeRateLimitIp(clientIp)}:$normalizedUsername';
    loginRateLimiter.check(clientIp);
    _ensureUserLoginAllowed(throttleKey);

    final user = database.getUserByUsername(username);
    final valid = await passwordHasher.verifyWithDummyTiming(
      password: password,
      storedHash: user?.passwordHash,
    );
    if (!valid || user == null || !user.isActive) {
      _recordFailedUserLogin(throttleKey);
      throw const UnauthorizedError('Invalid username or password.');
    }
    _userLoginAttempts.remove(throttleKey);
    return _issueSession(user, request);
  }

  /// Revokes the active session cookie if present and returns a clearing cookie
  /// header value.
  String logout(AuthRequestContext request) {
    final sessionToken = _extractCookie(request, sessionCookieName);
    if (sessionToken != null && sessionToken.isNotEmpty) {
      database.deleteSession(sha256Hex(sessionToken));
    }
    return _formatCookie(
      name: sessionCookieName,
      value: '',
      path: '/',
      maxAgeSeconds: 0,
      secure: _shouldUseSecureCookies(request),
    );
  }

  /// Starts an OIDC Authorization Code + PKCE S256 login flow with a
  /// SHA-256-bound `HttpOnly` browser cookie.
  Future<OidcLoginRedirect> startOidcLogin({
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

    oidcLoginRateLimiter.check(_resolveClientIp(request));

    final safeRedirect = _sanitizeRedirectPath(redirectPath);
    final pkce = OidcClient.generatePkcePair();
    final state = _generateRandomToken(32);
    final nonce = _generateRandomToken(24);
    final browserBinding = _generateRandomToken(32);

    final now = _clock().toUtc();
    database.insertOidcAuthState(
      stateHash: sha256Hex(state),
      nonce: nonce,
      codeVerifier: pkce.codeVerifier,
      browserBindingHash: sha256Hex(browserBinding),
      redirectPath: safeRedirect,
      expiresAt: now.add(oidcStateDuration),
      now: now,
    );

    final redirectUri = _buildOidcCallbackUri(request);
    final authorizationUri = await client.buildAuthorizationUrl(
      redirectUri: redirectUri,
      scopes: config.oidcScopes,
      state: state,
      nonce: nonce,
      codeChallenge: pkce.codeChallenge,
    );

    final bindingCookie = _formatCookie(
      name: oidcBindingCookieName,
      value: browserBinding,
      path: oidcCallbackPath,
      maxAgeSeconds: oidcStateDuration.inSeconds,
      secure: _shouldUseSecureCookies(request),
    );

    return OidcLoginRedirect(
      authorizationUri: authorizationUri,
      browserBindingCookie: bindingCookie,
    );
  }

  /// Completes an OIDC callback after consuming the one-time flow state and
  /// verifying the `browser_binding` cookie in constant time to prevent login
  /// CSRF.
  Future<OidcCallbackResult> handleOidcCallback({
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

    final storedState = database.consumeOidcAuthState(
      sha256Hex(state.trim()),
      now: _clock(),
    );
    if (storedState == null) {
      throw const UnauthorizedError('Invalid or expired OIDC flow state.');
    }

    final bindingCookie = _extractCookie(request, oidcBindingCookieName);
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

    final redirectUri = _buildOidcCallbackUri(request);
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

    final user = _provisionOrUpdateOidcUser(
      claims: claims,
      hasAdminGroup: hasAdminGroup,
      hasAdultGroup: hasAdultGroup,
    );

    final session = _issueSession(user, request);
    final clearBinding = _formatCookie(
      name: oidcBindingCookieName,
      value: '',
      path: oidcCallbackPath,
      maxAgeSeconds: 0,
      secure: _shouldUseSecureCookies(request),
    );

    return OidcCallbackResult(
      session: session,
      redirectPath: storedState.redirectPath,
      clearBrowserBindingCookie: clearBinding,
    );
  }

  /// Creates a per-user API key, storing only its SHA-256 digest and returning
  /// the plaintext secret exactly once.
  Map<String, Object?> createPersonalApiKey({
    required UserRecord user,
    required String name,
  }) {
    final trimmedName = name.trim();
    if (trimmedName.isEmpty) {
      throw const ValidationError('API key name must not be empty.');
    }
    final rawKey = 'us_${_generateRandomToken(32)}';
    final prefix = rawKey.substring(0, 10);
    final record = database.createApiKey(
      userId: user.id,
      name: trimmedName,
      keyPrefix: prefix,
      keyHash: sha256Hex(rawKey),
      now: _clock(),
    );
    redactor.registerEphemeral(rawKey);
    return <String, Object?>{
      ...PortalSerializers.personalApiKey(record),
      'key': rawKey,
    };
  }

  /// Lists personal API key metadata for [user].
  List<Map<String, Object?>> listPersonalApiKeys(UserRecord user) => database
      .listApiKeysForUser(user.id)
      .map(PortalSerializers.personalApiKey)
      .toList(growable: false);

  /// Revokes a personal API key owned by [user].
  void deletePersonalApiKey({required UserRecord user, required int apiKeyId}) {
    final deleted = database.deleteApiKey(apiKeyId, userId: user.id);
    if (!deleted) {
      throw NotFoundError('API key $apiKeyId was not found.');
    }
  }

  /// Computes whether `Set-Cookie` should emit the `Secure` attribute.
  bool _shouldUseSecureCookies(AuthRequestContext request) {
    final publicUrl = config.publicBaseUrl;
    if (publicUrl != null && publicUrl.toLowerCase().startsWith('https://')) {
      return true;
    }
    final expectedOrigin = extractRequestOrigin(
      requestUri: request.uri,
      directHost: request.remoteAddress,
      forwardedHostLines:
          request.headersAll['x-forwarded-host'] ?? const <String>[],
      forwardedProtocolLines:
          request.headersAll['x-forwarded-proto'] ?? const <String>[],
      policy: config.trustedProxies,
      publicBaseUrl: config.publicBaseUrl,
    );
    return expectedOrigin != null &&
        expectedOrigin.toLowerCase().startsWith('https://');
  }

  AuthContext _authenticateApiKey(String rawKey) {
    final keyHash = sha256Hex(rawKey);
    final record = database.getApiKeyByHash(keyHash);
    if (record == null || !constantTimeEqualsString(record.keyHash, keyHash)) {
      throw const UnauthorizedError('Invalid API key.');
    }
    final user = database.getUserById(record.userId);
    if (user == null || !user.isActive) {
      throw const UnauthorizedError('API key account is inactive.');
    }
    database.touchApiKeyLastUsed(record.id, now: _clock());
    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      database,
      config,
    );
    return AuthContext(
      user: user,
      authMethod: 'api_key',
      serverAllowAdult: serverAllowAdult,
      effectiveAllowAdult: AdultPolicy.effectiveAllowAdult(
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: user.allowAdult,
      ),
    );
  }

  AuthContext? _authenticateExternalProxy(AuthRequestContext request) {
    final directHost = request.remoteAddress;
    if (!config.trustedProxies.isTrusted(directHost)) {
      return null;
    }
    final remoteUser = _extractSingleStrictHeader(request, 'remote-user');
    if (remoteUser == null) {
      return null;
    }
    final remoteEmail = _extractSingleOptionalHeader(request, 'remote-email');
    final remoteName = _extractSingleOptionalHeader(request, 'remote-name');
    final remoteGroups = _extractRemoteGroups(request);
    final hasExplicitAdminPolicy =
        config.externalAdminUsers.isNotEmpty ||
        config.externalAdminGroups.isNotEmpty;
    final isExternalAdmin =
        config.externalAdminUsers.contains(remoteUser.toLowerCase()) ||
        remoteGroups.intersection(config.externalAdminGroups).isNotEmpty;

    final user = _resolveOrCreateExternalUser(
      remoteUser: remoteUser,
      remoteName: remoteName,
      remoteEmail: remoteEmail,
      hasExplicitAdminPolicy: hasExplicitAdminPolicy,
      isExternalAdmin: isExternalAdmin,
    );

    final serverAllowAdult = PortalSerializers.readServerAllowAdult(
      database,
      config,
    );
    return AuthContext(
      user: user,
      authMethod: 'external',
      serverAllowAdult: serverAllowAdult,
      effectiveAllowAdult: AdultPolicy.effectiveAllowAdult(
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: user.allowAdult,
      ),
    );
  }

  UserRecord _resolveOrCreateExternalUser({
    required String remoteUser,
    required String? remoteName,
    required String? remoteEmail,
    required bool hasExplicitAdminPolicy,
    required bool isExternalAdmin,
  }) {
    for (var attempt = 0; attempt < 3; attempt++) {
      final existing = database.getUserByUsername(remoteUser);
      if (existing != null) {
        if (!existing.isActive) {
          throw const UnauthorizedError('Account is disabled.');
        }
        final nextRole = hasExplicitAdminPolicy
            ? (isExternalAdmin ? UserRole.admin : UserRole.user)
            : existing.role;
        final demotedToUser =
            existing.role == UserRole.admin && nextRole == UserRole.user;
        if ((remoteName != null && remoteName != existing.displayName) ||
            (remoteEmail != null && remoteEmail != existing.email) ||
            nextRole != existing.role) {
          return database.updateUser(
            existing.id,
            displayName: remoteName,
            email: remoteEmail,
            role: nextRole,
            autoApprove: demotedToUser ? false : null,
            now: _clock(),
          );
        }
        return existing;
      }

      try {
        beforeCreateExternalUser?.call(remoteUser, attempt);
        final isFirstUser = database.countUsers() == 0;
        return !hasExplicitAdminPolicy && isFirstUser
            ? database.createInitialAdmin(
                username: remoteUser,
                displayName: remoteName ?? remoteUser,
                email: remoteEmail,
                allowAdult: false,
                now: _clock(),
              )
            : database.createUser(
                username: remoteUser,
                displayName: remoteName ?? remoteUser,
                email: remoteEmail,
                role: isExternalAdmin ? UserRole.admin : UserRole.user,
                autoApprove: isExternalAdmin,
                allowAdult: false,
                quotaLimit: defaultQuota,
                now: _clock(),
              );
      } on ConflictError {
        if (attempt == 2) {
          rethrow;
        }
      }
    }
    throw const ConflictError('Unable to provision external user.');
  }

  UserRecord _provisionOrUpdateOidcUser({
    required OidcClaims claims,
    required bool hasAdminGroup,
    required bool hasAdultGroup,
  }) {
    for (var attempt = 0; attempt < 3; attempt++) {
      final existing = database.getUserByOidcIdentity(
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
        return database.updateUser(
          existing.id,
          displayName: claims.displayName ?? existing.displayName,
          email: claims.email,
          role: nextRole,
          autoApprove: demotedToUser ? false : null,
          allowAdult: nextAllowAdult,
          now: _clock(),
        );
      }

      try {
        final isFirstUser = database.countUsers() == 0;
        final desiredUsername = _allocateUniqueUsername(claims.username);
        if (isFirstUser && config.oidcAdminGroups.isEmpty) {
          return database.createInitialAdmin(
            username: desiredUsername,
            displayName: claims.displayName ?? claims.username,
            email: claims.email,
            allowAdult: config.oidcAdultGroups.isNotEmpty
                ? hasAdultGroup
                : false,
            oidcIssuer: claims.issuer,
            oidcSubject: claims.subject,
            now: _clock(),
          );
        }
        return database.createUser(
          username: desiredUsername,
          displayName: claims.displayName ?? claims.username,
          email: claims.email,
          role: hasAdminGroup ? UserRole.admin : UserRole.user,
          autoApprove: hasAdminGroup,
          allowAdult: config.oidcAdultGroups.isNotEmpty ? hasAdultGroup : false,
          oidcIssuer: claims.issuer,
          oidcSubject: claims.subject,
          quotaLimit: defaultQuota,
          now: _clock(),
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
    if (database.getUserByUsername(candidate) == null) {
      return candidate;
    }
    for (var suffix = 2; suffix < 1000; suffix++) {
      final numbered = '$candidate-$suffix';
      if (database.getUserByUsername(numbered) == null) {
        return numbered;
      }
    }
    return '$candidate-${_generateRandomToken(4)}';
  }

  IssuedSession _issueSession(UserRecord user, AuthRequestContext request) {
    final rawToken = _generateRandomToken(32);
    final now = _clock().toUtc();
    database.deleteExpiredSessions(now: now);
    database.createSession(
      tokenHash: sha256Hex(rawToken),
      userId: user.id,
      expiresAt: now.add(sessionDuration),
      now: now,
    );
    final cookie = _formatCookie(
      name: sessionCookieName,
      value: rawToken,
      path: '/',
      maxAgeSeconds: sessionDuration.inSeconds,
      secure: _shouldUseSecureCookies(request),
    );
    return IssuedSession(
      user: user,
      sessionCookie: cookie,
      effectiveAllowAdult: computeEffectiveAllowAdult(user),
    );
  }

  String _buildOidcCallbackUri(AuthRequestContext request) {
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
    return '$origin$oidcCallbackPath';
  }

  String _resolveClientIp(AuthRequestContext request) {
    return extractClientIp(
      directHost: request.remoteAddress,
      forwardedForHeaderLines:
          request.headersAll['x-forwarded-for'] ?? const <String>[],
      policy: config.trustedProxies,
    );
  }

  int get _effectiveMaxFailedUserAttempts =>
      min(maxFailedUserAttempts, loginRateLimiter.maxRequests);

  void _ensureUserLoginAllowed(String key) {
    final now = _clock().toUtc();
    final window = loginRateLimiter.window;
    final cutoff = now.subtract(window);
    final timestamps = _userLoginAttempts.remove(key);
    if (timestamps == null) {
      return;
    }
    while (timestamps.isNotEmpty && !timestamps.first.isAfter(cutoff)) {
      timestamps.removeFirst();
    }
    if (timestamps.isEmpty) {
      return;
    }
    _userLoginAttempts[key] = timestamps;
    if (timestamps.length >= _effectiveMaxFailedUserAttempts) {
      final retryAfter = timestamps.first.add(window).difference(now);
      throw RateLimitError(
        'Rate limit exceeded. Try again later.',
        retryAfter: retryAfter.isNegative ? Duration.zero : retryAfter,
      );
    }
  }

  void _recordFailedUserLogin(String key) {
    final now = _clock().toUtc();
    final window = loginRateLimiter.window;
    final cutoff = now.subtract(window);
    var timestamps = _userLoginAttempts.remove(key);
    if (timestamps == null) {
      if (_userLoginAttempts.length >= loginRateLimiter.maxBuckets) {
        _userLoginAttempts.removeWhere(
          (_, bucket) => bucket.isEmpty || !bucket.last.isAfter(cutoff),
        );
        if (_userLoginAttempts.length >= loginRateLimiter.maxBuckets) {
          _userLoginAttempts.remove(_userLoginAttempts.keys.first);
        }
      }
      timestamps = Queue<DateTime>();
    } else {
      while (timestamps.isNotEmpty && !timestamps.first.isAfter(cutoff)) {
        timestamps.removeFirst();
      }
    }
    timestamps.addLast(now);
    _userLoginAttempts[key] = timestamps;
  }

  static void _enforcePasswordPolicy(String password) {
    if (password.length < minimumPasswordLength) {
      throw const ValidationError(
        'Password must be at least $minimumPasswordLength characters long.',
        code: 'password_too_short',
      );
    }
  }

  static String? _extractMachineApiKey(AuthRequestContext request) {
    final apiKeyHeaders = request.headersAll['x-api-key'];
    if (apiKeyHeaders != null && apiKeyHeaders.isNotEmpty) {
      if (apiKeyHeaders.length != 1) {
        throw const UnauthorizedError(
          'Multiple X-Api-Key headers are invalid.',
        );
      }
      final trimmed = apiKeyHeaders.first.trim();
      if (trimmed.isEmpty) {
        throw const UnauthorizedError('Empty X-Api-Key header.');
      }
      return trimmed;
    }
    final authHeaders = request.headersAll['authorization'];
    if (authHeaders != null && authHeaders.isNotEmpty) {
      if (authHeaders.length != 1) {
        throw const UnauthorizedError(
          'Multiple Authorization headers are invalid.',
        );
      }
      final raw = authHeaders.first.trim();
      if (raw.length >= 7 && raw.substring(0, 7).toLowerCase() == 'bearer ') {
        final token = raw.substring(7).trim();
        if (token.isEmpty) {
          throw const UnauthorizedError('Empty Bearer token.');
        }
        return token;
      }
    }
    return null;
  }

  static String? _extractSingleStrictHeader(
    AuthRequestContext request,
    String headerName,
  ) {
    final values = request.headersAll[headerName];
    if (values == null || values.length != 1) {
      return null;
    }
    final candidate = values.first.trim();
    if (candidate.isEmpty ||
        candidate.contains(',') ||
        _containsControlCharacters(candidate)) {
      return null;
    }
    return candidate;
  }

  static String? _extractSingleOptionalHeader(
    AuthRequestContext request,
    String headerName,
  ) {
    final values = request.headersAll[headerName];
    if (values == null || values.length != 1) {
      return null;
    }
    final candidate = values.first.trim();
    if (candidate.isEmpty || _containsControlCharacters(candidate)) {
      return null;
    }
    return candidate;
  }

  static Set<String> _extractRemoteGroups(AuthRequestContext request) {
    final values = request.headersAll['remote-groups'];
    if (values == null || values.isEmpty) {
      return const <String>{};
    }
    final groups = <String>{};
    for (final line in values) {
      if (_containsControlCharacters(line)) {
        return const <String>{};
      }
      for (final token in line.split(',')) {
        final normalized = token.trim().toLowerCase();
        if (normalized.isNotEmpty) {
          groups.add(normalized);
        }
      }
    }
    return groups;
  }

  static String? _extractCookie(AuthRequestContext request, String cookieName) {
    final cookieHeaders = request.headersAll['cookie'];
    if (cookieHeaders == null || cookieHeaders.isEmpty) {
      return null;
    }
    String? matched;
    for (final headerLine in cookieHeaders) {
      for (final segment in headerLine.split(';')) {
        final separator = segment.indexOf('=');
        if (separator <= 0) {
          continue;
        }
        final name = segment.substring(0, separator).trim();
        if (name == cookieName) {
          if (matched != null) {
            return null;
          }
          matched = segment.substring(separator + 1).trim();
        }
      }
    }
    return matched;
  }

  static String _formatCookie({
    required String name,
    required String value,
    required String path,
    required int maxAgeSeconds,
    required bool secure,
  }) {
    final buffer = StringBuffer()
      ..write(
        '$name=$value; Path=$path; HttpOnly; SameSite=Lax; Max-Age=$maxAgeSeconds',
      );
    if (secure) {
      buffer.write('; Secure');
    }
    return buffer.toString();
  }

  static String _sanitizeRedirectPath(String? rawRedirect) {
    if (rawRedirect == null || rawRedirect.trim().isEmpty) {
      return '/';
    }
    final trimmed = rawRedirect.trim();
    if (!trimmed.startsWith('/') ||
        trimmed.startsWith('//') ||
        trimmed.contains(r'\') ||
        _containsControlCharacters(trimmed)) {
      return '/';
    }
    return trimmed;
  }

  static bool _containsControlCharacters(String value) {
    for (var index = 0; index < value.length; index++) {
      final codeUnit = value.codeUnitAt(index);
      if (codeUnit < 0x20 || codeUnit == 0x7f) {
        return true;
      }
    }
    return false;
  }

  static String _generateRandomToken(int byteCount) {
    final bytes = List<int>.generate(byteCount, (_) => _random.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }
}
