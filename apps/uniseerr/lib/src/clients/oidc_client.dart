import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:pointycastle/export.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Generated PKCE S256 verifier and challenge pair.
@immutable
final class PkcePair {
  const PkcePair({required this.codeVerifier, required this.codeChallenge});

  final String codeVerifier;
  final String codeChallenge;
  String get method => 'S256';
}

/// Validated OIDC 1.0 discovery document.
@immutable
final class OidcDiscoveryDocument {
  OidcDiscoveryDocument({
    required this.issuer,
    required this.authorizationEndpoint,
    required this.tokenEndpoint,
    required this.jwksUri,
    this.userinfoEndpoint,
    List<String> codeChallengeMethodsSupported = const <String>[],
    List<String> tokenEndpointAuthMethodsSupported = const <String>[],
  }) : codeChallengeMethodsSupported = List<String>.unmodifiable(
         codeChallengeMethodsSupported,
       ),
       tokenEndpointAuthMethodsSupported = List<String>.unmodifiable(
         tokenEndpointAuthMethodsSupported,
       );

  final String issuer;
  final Uri authorizationEndpoint;
  final Uri tokenEndpoint;
  final Uri jwksUri;
  final Uri? userinfoEndpoint;
  final List<String> codeChallengeMethodsSupported;
  final List<String> tokenEndpointAuthMethodsSupported;
}

/// OAuth2/OIDC token exchange response.
@immutable
final class OidcTokenResponse {
  const OidcTokenResponse({
    required this.accessToken,
    required this.idToken,
    required this.tokenType,
    this.expiresIn,
    this.refreshToken,
  });

  final String accessToken;
  final String idToken;
  final String tokenType;
  final int? expiresIn;
  final String? refreshToken;
}

/// Verified claims extracted from an OIDC ID token.
@immutable
final class OidcClaims {
  OidcClaims({
    required this.issuer,
    required this.subject,
    required this.username,
    this.email,
    this.displayName,
    List<String> groups = const <String>[],
  }) : groups = List<String>.unmodifiable(groups);

  final String issuer;
  final String subject;
  final String username;
  final String? email;
  final String? displayName;
  final List<String> groups;
}

/// OIDC 1.0 client supporting HTTPS discovery, PKCE S256, token exchange,
/// JWKS caching with refresh cooldown, and real RS256/ES256 JWT verification.
class OidcClient {
  OidcClient({
    required String issuerUrl,
    required this.clientId,
    this._clientSecret,
    this.jwksRefreshCooldown = const Duration(seconds: 60),
    this.clockSkew = const Duration(seconds: 30),
    DateTime Function()? clock,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 20),
  }) : issuerUrl = _normalizeConfiguredIssuerUrl(issuerUrl),
       _clock = clock ?? DateTime.now,
       _httpClient =
           httpClient ?? PublicHttpClient(httpsOnly: true, timeout: timeout),
       _ownsClient = httpClient == null,
       _redactor = redactor ?? SecretRedactor() {
    if (clientId.trim().isEmpty) {
      throw const ValidationError('OIDC clientId must not be empty.');
    }
    _redactor.register(_clientSecret);
  }

  static const String _rsaSha256OidHex = '0609608648016503040201';
  static const int _minimumRsaModulusBits = 2048;

  final String issuerUrl;
  final String clientId;
  final String? _clientSecret;
  final Duration jwksRefreshCooldown;
  final Duration clockSkew;
  final DateTime Function() _clock;
  final http.Client _httpClient;
  final bool _ownsClient;
  final SecretRedactor _redactor;

  OidcDiscoveryDocument? _discovery;
  List<Map<String, Object?>> _cachedJwks = const <Map<String, Object?>>[];
  DateTime? _lastJwksFetchAt;

  /// Generates a cryptographically secure PKCE S256 verifier/challenge pair.
  static PkcePair generatePkcePair() {
    final random = Random.secure();
    final bytes = Uint8List.fromList(
      List<int>.generate(32, (_) => random.nextInt(256)),
    );
    final codeVerifier = _base64UrlNoPadding(bytes);
    final challengeBytes = sha256.convert(ascii.encode(codeVerifier)).bytes;
    final codeChallenge = _base64UrlNoPadding(
      Uint8List.fromList(challengeBytes),
    );
    return PkcePair(codeVerifier: codeVerifier, codeChallenge: codeChallenge);
  }

  /// Fetches and caches the provider's HTTPS OIDC discovery document.
  Future<OidcDiscoveryDocument> discover({bool forceRefresh = false}) async {
    if (_discovery != null && !forceRefresh) {
      return _discovery!;
    }
    final discoveryUrl = '$issuerUrl/.well-known/openid-configuration';
    final discoveryUri = _requireHttpsPublicUri(
      discoveryUrl,
      label: 'OIDC discovery URL',
    );
    final json = await _getJson(discoveryUri, 'OIDC discovery');
    final rawIssuer = _requireString(json, 'issuer', 'OIDC discovery');
    final normalizedDiscoveredIssuer = _tryNormalizeIssuerUrl(rawIssuer);
    if (normalizedDiscoveredIssuer == null ||
        normalizedDiscoveredIssuer != issuerUrl) {
      throw const UpstreamError(
        'OIDC discovery issuer does not match configured issuer URL.',
      );
    }
    final authorizationEndpoint = _requireHttpsPublicUri(
      _requireString(json, 'authorization_endpoint', 'OIDC discovery'),
      label: 'OIDC authorization_endpoint',
    );
    final tokenEndpoint = _requireHttpsPublicUri(
      _requireString(json, 'token_endpoint', 'OIDC discovery'),
      label: 'OIDC token_endpoint',
    );
    final jwksUri = _requireHttpsPublicUri(
      _requireString(json, 'jwks_uri', 'OIDC discovery'),
      label: 'OIDC jwks_uri',
    );
    final rawUserinfo = json['userinfo_endpoint'];
    final userinfoEndpoint = rawUserinfo is String && rawUserinfo.isNotEmpty
        ? _requireHttpsPublicUri(rawUserinfo, label: 'OIDC userinfo_endpoint')
        : null;
    final methods = <String>[
      if (json['code_challenge_methods_supported'] is List)
        for (final entry in json['code_challenge_methods_supported'] as List)
          if (entry is String && entry.isNotEmpty) entry,
    ];
    if (methods.isNotEmpty && !methods.contains('S256')) {
      throw const UpstreamError('OIDC provider does not support PKCE S256.');
    }
    final tokenAuthMethods = <String>[
      if (json['token_endpoint_auth_methods_supported'] is List)
        for (final entry
            in json['token_endpoint_auth_methods_supported'] as List)
          if (entry is String && entry.trim().isNotEmpty) entry.trim(),
    ];
    final document = OidcDiscoveryDocument(
      issuer: rawIssuer,
      authorizationEndpoint: authorizationEndpoint,
      tokenEndpoint: tokenEndpoint,
      jwksUri: jwksUri,
      userinfoEndpoint: userinfoEndpoint,
      codeChallengeMethodsSupported: methods,
      tokenEndpointAuthMethodsSupported: tokenAuthMethods,
    );
    _discovery = document;
    return document;
  }

  /// Builds the authorization redirect URL with PKCE S256 parameters.
  Future<Uri> buildAuthorizationUrl({
    required String redirectUri,
    required String scopes,
    required String state,
    required String nonce,
    required String codeChallenge,
  }) async {
    final document = await discover();
    return document.authorizationEndpoint.replace(
      queryParameters: <String, String>{
        ...document.authorizationEndpoint.queryParameters,
        'response_type': 'code',
        'client_id': clientId,
        'redirect_uri': redirectUri,
        'scope': scopes,
        'state': state,
        'nonce': nonce,
        'code_challenge': codeChallenge,
        'code_challenge_method': 'S256',
      },
    );
  }

  /// Exchanges an authorization code and PKCE verifier for tokens.
  Future<OidcTokenResponse> exchangeCodeForTokens({
    required String code,
    required String redirectUri,
    required String codeVerifier,
  }) async {
    final document = await discover();
    final hasClientSecret = _clientSecret != null && _clientSecret.isNotEmpty;
    final authMethods = document.tokenEndpointAuthMethodsSupported;
    final supportsBasic =
        authMethods.isEmpty || authMethods.contains('client_secret_basic');
    final supportsPost =
        authMethods.isEmpty || authMethods.contains('client_secret_post');
    final useBasicAuth =
        hasClientSecret &&
        supportsBasic &&
        _isPrintableAscii(clientId) &&
        _isPrintableAscii(_clientSecret);
    if (hasClientSecret && !useBasicAuth && !supportsPost) {
      throw const UpstreamError(
        'OIDC token endpoint does not support a compatible client authentication method.',
      );
    }

    final formBody = <String, String>{
      'grant_type': 'authorization_code',
      'code': code,
      'redirect_uri': redirectUri,
      if (!useBasicAuth) 'client_id': clientId,
      'code_verifier': codeVerifier,
      if (hasClientSecret && !useBasicAuth) 'client_secret': _clientSecret,
    };
    final request = http.Request('POST', document.tokenEndpoint)
      ..headers['content-type'] = 'application/x-www-form-urlencoded'
      ..headers['accept'] = 'application/json'
      ..bodyFields = formBody;
    if (useBasicAuth) {
      final encodedCredentials = base64Encode(
        ascii.encode(
          '${Uri.encodeQueryComponent(clientId)}:'
          '${Uri.encodeQueryComponent(_clientSecret)}',
        ),
      );
      _redactor.register(encodedCredentials);
      request.headers['authorization'] = 'Basic $encodedCredentials';
    }
    final http.Response response;
    try {
      final streamed = await _httpClient.send(request);
      response = await http.Response.fromStream(streamed);
    } on DomainError {
      rethrow;
    } catch (error) {
      throw UpstreamError(
        'OIDC token exchange failed: ${_redactor.redactString(error.toString())}',
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final safeBody = _redactor.redactString(response.body).trim();
      throw UpstreamError(
        safeBody.isEmpty
            ? 'HTTP ${response.statusCode} from OIDC token endpoint.'
            : 'HTTP ${response.statusCode} from OIDC token endpoint: $safeBody',
      );
    }
    final Map<String, Object?> json;
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is! Map) {
        throw const FormatException('Not an object');
      }
      json = Map<String, Object?>.from(decoded);
    } on FormatException {
      throw const UpstreamError('OIDC token endpoint returned invalid JSON.');
    }
    final accessToken = _requireString(json, 'access_token', 'OIDC token');
    final idToken = _requireString(json, 'id_token', 'OIDC token');
    final tokenType = (json['token_type'] as String?) ?? 'Bearer';
    _redactor
      ..registerEphemeral(accessToken)
      ..registerEphemeral(idToken);
    final rawRefresh = json['refresh_token'];
    if (rawRefresh is String) {
      _redactor.registerEphemeral(rawRefresh);
    }
    return OidcTokenResponse(
      accessToken: accessToken,
      idToken: idToken,
      tokenType: tokenType,
      expiresIn: json['expires_in'] is int ? json['expires_in'] as int : null,
      refreshToken: rawRefresh is String && rawRefresh.isNotEmpty
          ? rawRefresh
          : null,
    );
  }

  /// Verifies an ID token's RS256 or ES256 signature against cached JWKS (with
  /// refresh cooldown on cache miss) and validates all required OIDC claims.
  Future<OidcClaims> verifyIdToken({
    required String idToken,
    required String expectedNonce,
    String? accessToken,
  }) async {
    final segments = idToken.split('.');
    if (segments.length != 3 ||
        segments[0].isEmpty ||
        segments[1].isEmpty ||
        segments[2].isEmpty) {
      throw const UnauthorizedError('Malformed OIDC ID token.');
    }

    final header = _decodeJsonSegment(segments[0], 'header');
    final payload = _decodeJsonSegment(segments[1], 'payload');
    final Uint8List signatureBytes;
    try {
      signatureBytes = _decodeBase64Url(segments[2]);
    } on FormatException {
      throw const UnauthorizedError('Malformed OIDC ID token signature.');
    }

    final algorithm = header['alg'];
    if (algorithm != 'RS256' && algorithm != 'ES256') {
      throw UnauthorizedError(
        'Unsupported OIDC ID token algorithm: $algorithm.',
      );
    }
    final keyId = header['kid'] is String ? header['kid'] as String : null;
    final signingInput = Uint8List.fromList(
      ascii.encode('${segments[0]}.${segments[1]}'),
    );

    final verified = await _verifySignatureWithJwks(
      algorithm: algorithm as String,
      keyId: keyId,
      signingInput: signingInput,
      signatureBytes: signatureBytes,
    );
    if (!verified) {
      throw const UnauthorizedError(
        'OIDC ID token signature verification failed.',
      );
    }

    return _validateClaims(
      payload,
      expectedNonce: expectedNonce,
      accessToken: accessToken,
    );
  }

  /// Fetches JWKS respecting [jwksRefreshCooldown] unless [force] is `true`.
  Future<List<Map<String, Object?>>> fetchJwks({bool force = false}) async {
    final now = _clock().toUtc();
    if (!force &&
        _cachedJwks.isNotEmpty &&
        _lastJwksFetchAt != null &&
        now.difference(_lastJwksFetchAt!) < jwksRefreshCooldown) {
      return _cachedJwks;
    }
    final document = await discover();
    final json = await _getJson(document.jwksUri, 'OIDC JWKS');
    final rawKeys = json['keys'];
    if (rawKeys is! List) {
      throw const UpstreamError('OIDC JWKS response is missing keys array.');
    }
    final keys = <Map<String, Object?>>[
      for (final entry in rawKeys)
        if (entry is Map) Map<String, Object?>.from(entry),
    ];
    _cachedJwks = List<Map<String, Object?>>.unmodifiable(keys);
    _lastJwksFetchAt = now;
    return _cachedJwks;
  }

  void close() {
    if (_ownsClient) {
      _httpClient.close();
    }
  }

  Future<bool> _verifySignatureWithJwks({
    required String algorithm,
    required String? keyId,
    required Uint8List signingInput,
    required Uint8List signatureBytes,
  }) async {
    if (_cachedJwks.isEmpty) {
      await fetchJwks(force: true);
    }
    if (_tryVerifyAgainstKeys(
      keys: _cachedJwks,
      algorithm: algorithm,
      keyId: keyId,
      signingInput: signingInput,
      signatureBytes: signatureBytes,
    )) {
      return true;
    }
    final now = _clock().toUtc();
    final cooldownElapsed =
        _lastJwksFetchAt == null ||
        now.difference(_lastJwksFetchAt!) >= jwksRefreshCooldown;
    if (!cooldownElapsed) {
      return false;
    }
    final refreshed = await fetchJwks(force: true);
    return _tryVerifyAgainstKeys(
      keys: refreshed,
      algorithm: algorithm,
      keyId: keyId,
      signingInput: signingInput,
      signatureBytes: signatureBytes,
    );
  }

  static bool _tryVerifyAgainstKeys({
    required List<Map<String, Object?>> keys,
    required String algorithm,
    required String? keyId,
    required Uint8List signingInput,
    required Uint8List signatureBytes,
  }) {
    final expectedKeyType = algorithm == 'RS256' ? 'RSA' : 'EC';
    for (final jwk in keys) {
      if (jwk['kty'] != expectedKeyType) {
        continue;
      }
      final use = jwk['use'];
      if (use != null && use != 'sig') {
        continue;
      }
      final keyOperations = jwk['key_ops'];
      if (keyOperations != null) {
        if (keyOperations is! List || !keyOperations.contains('verify')) {
          continue;
        }
      }
      final jwkAlgorithm = jwk['alg'];
      if (jwkAlgorithm != null && jwkAlgorithm != algorithm) {
        continue;
      }
      if (keyId != null && jwk['kid'] != keyId) {
        continue;
      }
      final matched = algorithm == 'RS256'
          ? _verifyRs256(jwk, signingInput, signatureBytes)
          : _verifyEs256(jwk, signingInput, signatureBytes);
      if (matched) {
        return true;
      }
    }
    return false;
  }

  static bool _verifyRs256(
    Map<String, Object?> jwk,
    Uint8List signingInput,
    Uint8List signatureBytes,
  ) {
    final rawModulus = jwk['n'];
    final rawExponent = jwk['e'];
    if (rawModulus is! String || rawExponent is! String) {
      return false;
    }
    try {
      final modulusBytes = _decodeBase64Url(rawModulus);
      final exponentBytes = _decodeBase64Url(rawExponent);
      final modulus = _bytesToUnsignedBigInt(modulusBytes);
      final exponent = _bytesToUnsignedBigInt(exponentBytes);
      if (modulus.bitLength < _minimumRsaModulusBits ||
          exponent <= BigInt.one ||
          exponent.isEven) {
        return false;
      }
      final expectedSignatureLength = (modulus.bitLength + 7) ~/ 8;
      if (signatureBytes.length != expectedSignatureLength) {
        return false;
      }
      final signer = RSASigner(SHA256Digest(), _rsaSha256OidHex)
        ..init(
          false,
          PublicKeyParameter<RSAPublicKey>(RSAPublicKey(modulus, exponent)),
        );
      return signer.verifySignature(signingInput, RSASignature(signatureBytes));
    } on Object {
      return false;
    }
  }

  static bool _verifyEs256(
    Map<String, Object?> jwk,
    Uint8List signingInput,
    Uint8List signatureBytes,
  ) {
    if (jwk['crv'] != 'P-256') {
      return false;
    }
    final rawX = jwk['x'];
    final rawY = jwk['y'];
    if (rawX is! String || rawY is! String || signatureBytes.length != 64) {
      return false;
    }
    try {
      final xBytes = _decodeBase64Url(rawX);
      final yBytes = _decodeBase64Url(rawY);
      if (xBytes.length != 32 || yBytes.length != 32) {
        return false;
      }
      final domainParameters = ECDomainParameters('prime256v1');
      final encodedPoint = Uint8List(65)
        ..[0] = 0x04
        ..setRange(1, 33, xBytes)
        ..setRange(33, 65, yBytes);
      final point = domainParameters.curve.decodePoint(encodedPoint);
      if (point == null || point.isInfinity) {
        return false;
      }
      final r = _bytesToUnsignedBigInt(signatureBytes.sublist(0, 32));
      final s = _bytesToUnsignedBigInt(signatureBytes.sublist(32, 64));
      if (r <= BigInt.zero ||
          r >= domainParameters.n ||
          s <= BigInt.zero ||
          s >= domainParameters.n) {
        return false;
      }
      final signer = ECDSASigner(SHA256Digest())
        ..init(
          false,
          PublicKeyParameter<ECPublicKey>(ECPublicKey(point, domainParameters)),
        );
      return signer.verifySignature(signingInput, ECSignature(r, s));
    } on Object {
      return false;
    }
  }

  OidcClaims _validateClaims(
    Map<String, Object?> payload, {
    required String expectedNonce,
    String? accessToken,
  }) {
    final rawIssuer = payload['iss'];
    if (rawIssuer is! String) {
      throw const UnauthorizedError('OIDC ID token issuer mismatch.');
    }
    final normalizedIssuer = _tryNormalizeIssuerUrl(rawIssuer);
    if (normalizedIssuer == null || normalizedIssuer != issuerUrl) {
      throw const UnauthorizedError('OIDC ID token issuer mismatch.');
    }
    final rawAudience = payload['aud'];
    final bool audienceMatches;
    final bool multiAudience;
    if (rawAudience is String) {
      audienceMatches = rawAudience == clientId;
      multiAudience = false;
    } else if (rawAudience is List) {
      audienceMatches = rawAudience.contains(clientId);
      multiAudience = rawAudience.length > 1;
    } else {
      audienceMatches = false;
      multiAudience = false;
    }
    if (!audienceMatches) {
      throw const UnauthorizedError('OIDC ID token audience mismatch.');
    }
    if (multiAudience && payload['azp'] != clientId) {
      throw const UnauthorizedError('OIDC ID token authorized party mismatch.');
    }

    final nowSeconds = _clock().toUtc().millisecondsSinceEpoch / 1000.0;
    final skewSeconds = clockSkew.inMilliseconds / 1000.0;
    final expiration = payload['exp'];
    if (expiration is! num ||
        !expiration.isFinite ||
        nowSeconds >= expiration + skewSeconds) {
      throw const UnauthorizedError('OIDC ID token has expired.');
    }
    final notBefore = payload['nbf'];
    if (notBefore != null) {
      if (notBefore is! num ||
          !notBefore.isFinite ||
          nowSeconds + skewSeconds < notBefore) {
        throw const UnauthorizedError('OIDC ID token is not yet valid.');
      }
    }
    if (payload.containsKey('iat')) {
      final issuedAt = payload['iat'];
      if (issuedAt is! num ||
          !issuedAt.isFinite ||
          issuedAt > nowSeconds + skewSeconds) {
        throw const UnauthorizedError('OIDC ID token iat claim is invalid.');
      }
    }
    if (payload.containsKey('at_hash') &&
        accessToken != null &&
        accessToken.isNotEmpty) {
      final atHash = payload['at_hash'];
      if (atHash is! String || atHash.isEmpty) {
        throw const UnauthorizedError('OIDC ID token at_hash mismatch.');
      }
      final List<int> accessTokenBytes;
      try {
        accessTokenBytes = ascii.encode(accessToken);
      } on ArgumentError {
        throw const UnauthorizedError('OIDC ID token at_hash mismatch.');
      }
      final digest = sha256.convert(accessTokenBytes).bytes;
      final expectedAtHash = _base64UrlNoPadding(
        Uint8List.fromList(digest.sublist(0, digest.length ~/ 2)),
      );
      if (!constantTimeEqualsString(atHash, expectedAtHash)) {
        throw const UnauthorizedError('OIDC ID token at_hash mismatch.');
      }
    }

    final nonce = payload['nonce'];
    if (nonce is! String ||
        nonce.isEmpty ||
        !constantTimeEqualsString(nonce, expectedNonce)) {
      throw const UnauthorizedError('OIDC ID token nonce mismatch.');
    }

    final subject = payload['sub'];
    if (subject is! String || subject.trim().isEmpty) {
      throw const UnauthorizedError('OIDC ID token is missing sub claim.');
    }
    final email = _optionalString(payload['email']);
    final preferredUsername = _optionalString(payload['preferred_username']);
    final nickname = _optionalString(payload['nickname']);
    final displayName = _optionalString(payload['name']) ?? preferredUsername;
    final username = preferredUsername ?? nickname ?? email ?? subject.trim();
    final groups = <String>[
      if (payload['groups'] is List)
        for (final group in payload['groups'] as List)
          if (group is String && group.trim().isNotEmpty) group.trim(),
    ];

    return OidcClaims(
      issuer: rawIssuer,
      subject: subject.trim(),
      username: username,
      email: email,
      displayName: displayName,
      groups: groups,
    );
  }

  Future<Map<String, Object?>> _getJson(Uri uri, String label) async {
    final http.Response response;
    try {
      final request = http.Request('GET', uri)
        ..headers['accept'] = 'application/json';
      final streamed = await _httpClient.send(request);
      response = await http.Response.fromStream(streamed);
    } on DomainError {
      rethrow;
    } catch (error) {
      throw UpstreamError(
        '$label request failed: ${_redactor.redactString(error.toString())}',
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final safeBody = _redactor.redactString(response.body).trim();
      throw UpstreamError(
        safeBody.isEmpty
            ? 'HTTP ${response.statusCode} from $label.'
            : 'HTTP ${response.statusCode} from $label: $safeBody',
      );
    }
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, Object?>) {
        return decoded;
      }
      if (decoded is Map) {
        return Map<String, Object?>.from(decoded);
      }
    } on FormatException {
      throw UpstreamError('$label returned invalid JSON.');
    }
    throw UpstreamError('Expected JSON object from $label.');
  }

  static String _normalizeConfiguredIssuerUrl(String rawIssuer) {
    final normalized = _tryNormalizeIssuerUrl(rawIssuer);
    if (normalized == null) {
      throw const ValidationError(
        'OIDC issuer URL must be a strict public HTTPS URL.',
      );
    }
    return normalized;
  }

  static String? _tryNormalizeIssuerUrl(String rawIssuer) {
    final trimmed = rawIssuer.trim();
    final validated = validateStrictPublicHttpUrl(trimmed, httpsOnly: true);
    if (validated == null) {
      return null;
    }
    return trimmed.endsWith('/')
        ? trimmed.substring(0, trimmed.length - 1)
        : trimmed;
  }

  static Uri _requireHttpsPublicUri(String rawUrl, {required String label}) {
    final uri = validateStrictPublicHttpUrl(rawUrl, httpsOnly: true);
    if (uri == null) {
      throw UpstreamError('$label must be a strict public HTTPS URL.');
    }
    return uri;
  }

  static String _requireString(
    Map<String, Object?> json,
    String key,
    String label,
  ) {
    final value = json[key];
    if (value is! String || value.trim().isEmpty) {
      throw UpstreamError('$label response is missing string "$key".');
    }
    return value.trim();
  }

  static Map<String, Object?> _decodeJsonSegment(String segment, String label) {
    try {
      final decoded = jsonDecode(utf8.decode(_decodeBase64Url(segment)));
      if (decoded is Map) {
        return Map<String, Object?>.from(decoded);
      }
    } on FormatException {
      throw UnauthorizedError('Malformed OIDC ID token $label.');
    }
    throw UnauthorizedError('OIDC ID token $label must be a JSON object.');
  }

  static Uint8List _decodeBase64Url(String input) =>
      base64Url.decode(base64Url.normalize(input));

  static String _base64UrlNoPadding(Uint8List bytes) =>
      base64UrlEncode(bytes).replaceAll('=', '');

  static BigInt _bytesToUnsignedBigInt(List<int> bytes) {
    if (bytes.isEmpty) {
      throw const FormatException('Cannot decode empty integer byte sequence.');
    }
    var result = BigInt.zero;
    for (final byte in bytes) {
      result = (result << 8) | BigInt.from(byte);
    }
    return result;
  }

  static String? _optionalString(Object? value) {
    if (value is String && value.trim().isNotEmpty) {
      return value.trim();
    }
    return null;
  }

  static bool _isPrintableAscii(String value) {
    for (var index = 0; index < value.length; index++) {
      final codeUnit = value.codeUnitAt(index);
      if (codeUnit < 0x20 || codeUnit > 0x7e) {
        return false;
      }
    }
    return true;
  }
}
