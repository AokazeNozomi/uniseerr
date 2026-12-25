import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as path;
import 'package:pointycastle/export.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr/uniseerr.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

final class _FakePasswordHasher implements PasswordHasher {
  @override
  Future<String> hash(String password) async => 'fake\$${sha256Hex(password)}';

  @override
  Future<bool> verify(String password, String encodedHash) async =>
      encodedHash == 'fake\$${sha256Hex(password)}';

  @override
  Future<bool> verifyWithDummyTiming({
    required String password,
    required String? storedHash,
  }) async {
    if (storedHash == null || storedHash.isEmpty) {
      return false;
    }
    return verify(password, storedHash);
  }
}

final class _SignedOidcFixture {
  _SignedOidcFixture({
    required this.issuerUrl,
    required this.clientId,
    required this.clock,
  }) {
    final domain = ECDomainParameters('prime256v1');
    final random = FortunaRandom()
      ..seed(
        KeyParameter(
          Uint8List.fromList(List<int>.generate(32, (index) => index + 7)),
        ),
      );
    final generator = ECKeyGenerator()
      ..init(ParametersWithRandom(ECKeyGeneratorParameters(domain), random));
    final pair = generator.generateKeyPair();
    privateKey = pair.privateKey;
    final publicKey = pair.publicKey;
    final point = publicKey.Q!;
    final xBytes = _bigIntToFixedBytes(point.x!.toBigInteger()!, 32);
    final yBytes = _bigIntToFixedBytes(point.y!.toBigInteger()!, 32);
    jwks = <String, Object?>{
      'keys': <Map<String, Object?>>[
        <String, Object?>{
          'kty': 'EC',
          'crv': 'P-256',
          'use': 'sig',
          'alg': 'ES256',
          'kid': 'test-ec-1',
          'x': _b64Url(xBytes),
          'y': _b64Url(yBytes),
        },
      ],
    };
  }

  final String issuerUrl;
  final String clientId;
  final DateTime Function() clock;
  late final ECPrivateKey privateKey;
  late final Map<String, Object?> jwks;
  String lastNonce = '';
  List<String> groups = const <String>['users'];
  String subject = 'oidc-user-1';
  String preferredUsername = 'oidc-alice';
  String? forcedAtHash;

  String signIdToken({required String nonce, String? atHash}) {
    final nowSeconds = clock().toUtc().millisecondsSinceEpoch ~/ 1000;
    final header = _b64Url(
      utf8.encode(
        jsonEncode(<String, Object?>{'alg': 'ES256', 'kid': 'test-ec-1'}),
      ),
    );
    final payload = _b64Url(
      utf8.encode(
        jsonEncode(<String, Object?>{
          'iss': issuerUrl,
          'sub': subject,
          'aud': clientId,
          'exp': nowSeconds + 600,
          'iat': nowSeconds,
          'nonce': nonce,
          'at_hash': ?atHash,
          'preferred_username': preferredUsername,
          'name': 'OIDC Alice',
          'email': 'alice@example.com',
          'groups': groups,
        }),
      ),
    );
    final signingInput = Uint8List.fromList(ascii.encode('$header.$payload'));
    final signer = ECDSASigner(SHA256Digest())
      ..init(
        true,
        ParametersWithRandom(
          PrivateKeyParameter<ECPrivateKey>(privateKey),
          FortunaRandom()..seed(
            KeyParameter(
              Uint8List.fromList(
                List<int>.generate(32, (index) => (index * 3 + 11) % 256),
              ),
            ),
          ),
        ),
      );
    final sig = signer.generateSignature(signingInput) as ECSignature;
    final rawSig = Uint8List(64)
      ..setRange(0, 32, _bigIntToFixedBytes(sig.r, 32))
      ..setRange(32, 64, _bigIntToFixedBytes(sig.s, 32));
    return '$header.$payload.${_b64Url(rawSig)}';
  }

  MockClient createMockClient() {
    return MockClient((request) async {
      if (request.url.path.endsWith('/.well-known/openid-configuration')) {
        return http.Response(
          jsonEncode(<String, Object?>{
            'issuer': issuerUrl,
            'authorization_endpoint': '$issuerUrl/authorize',
            'token_endpoint': '$issuerUrl/token',
            'jwks_uri': '$issuerUrl/jwks',
            'code_challenge_methods_supported': const <String>['S256'],
          }),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      }
      if (request.url.path.endsWith('/jwks')) {
        return http.Response(
          jsonEncode(jwks),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      }
      if (request.url.path.endsWith('/token')) {
        final idToken = signIdToken(nonce: lastNonce, atHash: forcedAtHash);
        return http.Response(
          jsonEncode(<String, Object?>{
            'access_token': 'access-token-secret',
            'id_token': idToken,
            'token_type': 'Bearer',
          }),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      }
      return http.Response('not found', 404);
    });
  }

  static String _b64Url(List<int> bytes) =>
      base64UrlEncode(bytes).replaceAll('=', '');

  static Uint8List _bigIntToFixedBytes(BigInt value, int length) {
    final result = Uint8List(length);
    var remaining = value;
    for (var index = length - 1; index >= 0; index--) {
      result[index] = (remaining & BigInt.from(0xff)).toInt();
      remaining = remaining >> 8;
    }
    return result;
  }
}

final Uint8List _validPngBytes = Uint8List.fromList(const <int>[
  0x89,
  0x50,
  0x4e,
  0x47,
  0x0d,
  0x0a,
  0x1a,
  0x0a,
  0x00,
  0x00,
  0x00,
  0x0d,
  0x49,
  0x48,
  0x44,
  0x52,
  0x00,
  0x00,
  0x00,
  0x01,
  0x00,
  0x00,
  0x00,
  0x01,
  0x08,
  0x06,
  0x00,
  0x00,
  0x00,
  0x1f,
  0x15,
  0xc4,
  0x89,
]);

String _extractCookieValue(String setCookieHeader, String name) {
  final firstSegment = setCookieHeader.split(';').first.trim();
  final parts = firstSegment.split('=');
  if (parts.length == 2 && parts.first == name) {
    return parts[1];
  }
  throw StateError('Cookie $name not found in "$setCookieHeader"');
}

Future<void> main() async {
  final store = (await ProviderExtension.stores()).entries.single;
  final coverHost = (store.value['covers']! as List).first as String;

  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('uniseerr_auth_test_');
    final swaggerDir = Directory(
      path.join(tempDir.path, 'static', 'swagger-ui'),
    )..createSync(recursive: true);
    File(path.join(swaggerDir.path, 'swagger-ui.css'))
        .writeAsStringSync('/* swagger css */');
    File(path.join(swaggerDir.path, 'swagger-ui-bundle.js'))
        .writeAsStringSync('// swagger js');
    File(path.join(tempDir.path, 'static', 'index.html'))
        .writeAsStringSync('<html><body>SPA</body></html>');
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('Local auth, CSRF, API keys, and Swagger UI security', () {
    test('setup, login, logout, personal API keys, query-key rejection, CSRF, and 415', () async {
      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          staticDir: path.join(tempDir.path, 'static'),
          publicBaseUrl: 'https://uniseerr.example.com',
        ),
        database: UniseerrDatabase.inMemory(),
        passwordHasher: _FakePasswordHasher(),
      );
      addTearDown(app.close);

      // Unauthenticated Swagger UI & assets blocked with 401.
      for (final protectedPath in const <String>[
        '/api-docs',
        '/api-docs/swagger-init.js',
        '/api-docs/openapi.yaml',
        '/swagger-ui/swagger-ui.css',
        '/swagger-ui/swagger-ui-bundle.js',
      ]) {
        final response = await app.handler(
          shelf.Request(
            'GET',
            Uri.parse('http://localhost:8080$protectedPath'),
          ),
        );
        expect(
          response.statusCode,
          401,
          reason: 'Expected 401 for $protectedPath',
        );
      }

      // Case-insensitive, multi-slash, and percent-encoded reserved paths never fall back to SPA index.html.
      for (final mixedPath in const <String>[
        '/Swagger-UI/swagger-ui.css',
        '/API-DOCS',
        '/Api/v1/missing',
        '/%61pi/v1/system/status',
        '/api%2Fv1/system/status',
        '/swagger-ui%2Fswagger-ui-bundle.js',
        '///swagger-ui/swagger-ui-bundle.js',
        '///api/v1/missing',
        '/%2f%2fapi-docs',
      ]) {
        final response = await app.handler(
          shelf.Request('GET', Uri.parse('http://localhost:8080$mixedPath')),
        );
        expect(
          response.statusCode,
          anyOf(401, 404),
          reason: 'Expected 401/404 for $mixedPath',
        );
        expect(response.headers['content-type'], contains('application/json'));
        expect(response.headers['cache-control'], contains('no-store'));
      }
      // Dart's Uri.parse decodes unreserved %73 -> 's', routing directly to the
      // authenticated /swagger-ui/<file> handler (401 JSON, never static JS/HTML).
      final encodedSwagger = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/%73wagger-ui/swagger-ui-bundle.js'),
        ),
      );
      expect(encodedSwagger.statusCode, 401);
      expect(
        encodedSwagger.headers['content-type'],
        contains('application/json'),
      );

      // Setup rejects missing Origin (CSRF).
      final missingOrigin = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('https://uniseerr.example.com/api/v1/auth/setup'),
          headers: const <String, String>{'content-type': 'application/json'},
          body: jsonEncode(<String, Object?>{
            'username': 'admin',
            'password': 'strong-password-123',
          }),
        ),
      );
      expect(missingOrigin.statusCode, 403);

      // Setup rejects non-JSON Content-Type (415).
      final badContentType = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('https://uniseerr.example.com/api/v1/auth/setup'),
          headers: const <String, String>{
            'origin': 'https://uniseerr.example.com',
            'content-type': 'text/plain',
          },
          body: '{}',
        ),
      );
      expect(badContentType.statusCode, 415);

      // Setup creates initial admin with Secure cookie (PUBLIC_BASE_URL HTTPS).
      final setupResponse = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('https://uniseerr.example.com/api/v1/auth/setup'),
          headers: const <String, String>{
            'origin': 'https://uniseerr.example.com',
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{
            'username': 'admin',
            'password': 'strong-password-123',
          }),
        ),
      );
      expect(setupResponse.statusCode, 201);
      final setCookie = setupResponse.headers['set-cookie']!;
      expect(setCookie, contains('HttpOnly'));
      expect(setCookie, contains('Secure'));
      final sessionToken = _extractCookieValue(
        setCookie,
        AuthService.sessionCookieName,
      );

      // Authenticated Swagger UI & allowlisted assets succeed; traversal denied.
      final cssResponse = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('https://uniseerr.example.com/swagger-ui/swagger-ui.css'),
          headers: <String, String>{
            'cookie': '${AuthService.sessionCookieName}=$sessionToken',
          },
        ),
      );
      expect(cssResponse.statusCode, 200);
      final forbiddenAsset = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('https://uniseerr.example.com/swagger-ui/index.html'),
          headers: <String, String>{
            'cookie': '${AuthService.sessionCookieName}=$sessionToken',
          },
        ),
      );
      expect(forbiddenAsset.statusCode, 404);

      // Create personal API key.
      final createKeyResponse = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('https://uniseerr.example.com/api/v1/users/me/api-keys'),
          headers: <String, String>{
            'origin': 'https://uniseerr.example.com',
            'content-type': 'application/json',
            'cookie': '${AuthService.sessionCookieName}=$sessionToken',
          },
          body: jsonEncode(<String, Object?>{'name': 'CLI Key'}),
        ),
      );
      expect(createKeyResponse.statusCode, 201);
      final createdKeyJson = jsonDecode(
        await createKeyResponse.readAsString(),
      ) as Map<String, Object?>;
      final rawApiKey = createdKeyJson['key'] as String;
      expect(rawApiKey, startsWith('us_'));

      // Valid API key works via X-Api-Key and Bearer.
      final apiKeyStatus = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('https://uniseerr.example.com/api/v1/auth/status'),
          headers: <String, String>{'x-api-key': rawApiKey},
        ),
      );
      expect(
        (jsonDecode(await apiKeyStatus.readAsString())
            as Map<String, Object?>)['authenticated'],
        isTrue,
      );

      // Machine API key rejected on personal API key management routes (403).
      final apiKeyListDenied = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('https://uniseerr.example.com/api/v1/users/me/api-keys'),
          headers: <String, String>{'x-api-key': rawApiKey},
        ),
      );
      expect(apiKeyListDenied.statusCode, 403);
      final apiKeyCreateDenied = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('https://uniseerr.example.com/api/v1/users/me/api-keys'),
          headers: <String, String>{
            'x-api-key': rawApiKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{'name': 'Escalate'}),
        ),
      );
      expect(apiKeyCreateDenied.statusCode, 403);
      final apiKeyDeleteDenied = await app.handler(
        shelf.Request(
          'DELETE',
          Uri.parse(
            'https://uniseerr.example.com/api/v1/users/me/api-keys/${createdKeyJson['id']}',
          ),
          headers: <String, String>{'x-api-key': rawApiKey},
        ),
      );
      expect(apiKeyDeleteDenied.statusCode, 403);

      // Invalid API key MUST NOT fall back to valid session cookie (401).
      final invalidMachineWithCookie = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('https://uniseerr.example.com/api/v1/requests'),
          headers: <String, String>{
            'x-api-key': 'us_invalid_key',
            'cookie': '${AuthService.sessionCookieName}=$sessionToken',
          },
        ),
      );
      expect(invalidMachineWithCookie.statusCode, 401);

      // Query-string API key rejected with 401.
      final queryKey = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'https://uniseerr.example.com/api/v1/requests?api_key=$rawApiKey',
          ),
        ),
      );
      expect(queryKey.statusCode, 401);

      // Logout clears cookie and invalidates session.
      final logoutResponse = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('https://uniseerr.example.com/api/v1/auth/logout'),
          headers: <String, String>{
            'origin': 'https://uniseerr.example.com',
            'content-type': 'application/json',
            'cookie': '${AuthService.sessionCookieName}=$sessionToken',
          },
          body: '{}',
        ),
      );
      expect(logoutResponse.statusCode, 204);
      final afterLogout = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('https://uniseerr.example.com/api/v1/requests'),
          headers: <String, String>{
            'cookie': '${AuthService.sessionCookieName}=$sessionToken',
          },
        ),
      );
      expect(afterLogout.statusCode, 401);
    });
  });

  group('AUTH_MODE=external proxy trust', () {
    test('fails closed for untrusted proxy and multi-valued Remote-User, accepts single trusted header', () async {
      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          authMode: AuthMode.external,
          trustedProxies: TrustedProxyPolicy.parse('10.0.0.0/8'),
        ),
        database: UniseerrDatabase.inMemory(),
        directHostResolver: (request) => request.headers['x-test-direct-ip'],
      );
      addTearDown(app.close);

      // Untrusted source IP spoofing Remote-User -> 401.
      final untrusted = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/requests'),
          headers: const <String, String>{
            'x-test-direct-ip': '192.168.1.50',
            'remote-user': 'alice',
          },
        ),
      );
      expect(untrusted.statusCode, 401);

      // Trusted IP with comma-separated multi-user header -> 401.
      final multiUser = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/requests'),
          headers: const <String, String>{
            'x-test-direct-ip': '10.0.0.5',
            'remote-user': 'alice, admin',
          },
        ),
      );
      expect(multiUser.statusCode, 401);

      // Trusted IP with single clean Remote-User -> 200 and auto-provisions.
      final trusted = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/auth/status'),
          headers: const <String, String>{
            'x-test-direct-ip': '10.0.0.5',
            'remote-user': 'alice',
            'remote-email': 'alice@example.com',
          },
        ),
      );
      expect(trusted.statusCode, 200);
      final status =
          jsonDecode(await trusted.readAsString()) as Map<String, Object?>;
      expect(status['authenticated'], isTrue);
      expect((status['user'] as Map<String, Object?>)['username'], 'alice');
    });
  });

  group('OIDC PKCE + browser-binding cookie verification', () {
    test('blocks login CSRF when browser_binding cookie is missing or mismatched, and succeeds when bound', () async {
      final now = DateTime.utc(2026, 12, 23, 20, 0);
      final oidcFixture = _SignedOidcFixture(
        issuerUrl: 'https://auth.example.com',
        clientId: 'uniseerr-client',
        clock: () => now,
      );
      final oidcClient = OidcClient(
        issuerUrl: oidcFixture.issuerUrl,
        clientId: oidcFixture.clientId,
        httpClient: oidcFixture.createMockClient(),
        clock: () => now,
      );
      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          authMode: AuthMode.oidc,
          publicBaseUrl: 'https://uniseerr.example.com',
          oidcIssuerUrl: oidcFixture.issuerUrl,
          oidcClientId: oidcFixture.clientId,
          oidcAllowedGroups: const <String>{'users', 'admins'},
          oidcAdminGroups: const <String>{'admins'},
          oidcAdultGroups: const <String>{'adults'},
        ),
        database: UniseerrDatabase.inMemory(),
        oidcClient: oidcClient,
        clock: () => now,
      );
      addTearDown(() {
        app.close();
        oidcClient.close();
      });

      // Start flow 1 -> capture state & browser binding cookie.
      final login1 = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('https://uniseerr.example.com/api/v1/auth/oidc/login'),
        ),
      );
      expect(login1.statusCode, 302);
      final location1 = Uri.parse(login1.headers['location']!);
      final state1 = location1.queryParameters['state']!;
      oidcFixture.lastNonce = location1.queryParameters['nonce']!;
      expect(location1.queryParameters['code_challenge_method'], 'S256');
      final bindingHeader1 = login1.headers['set-cookie']!;
      expect(bindingHeader1, contains('Path=/api/v1/auth/oidc/callback'));
      expect(bindingHeader1, contains('HttpOnly'));
      final bindingValue1 = _extractCookieValue(
        bindingHeader1,
        AuthService.oidcBindingCookieName,
      );

      // Missing browser_binding cookie -> 401 (login CSRF blocked).
      final missingCookie = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'https://uniseerr.example.com/api/v1/auth/oidc/callback?code=abc&state=$state1',
          ),
        ),
      );
      expect(missingCookie.statusCode, 401);

      // Start flow 2 -> wrong cookie rejected with 401.
      final login2 = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('https://uniseerr.example.com/api/v1/auth/oidc/login'),
        ),
      );
      final location2 = Uri.parse(login2.headers['location']!);
      final state2 = location2.queryParameters['state']!;
      oidcFixture.lastNonce = location2.queryParameters['nonce']!;
      final wrongCookie = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'https://uniseerr.example.com/api/v1/auth/oidc/callback?code=abc&state=$state2',
          ),
          headers: <String, String>{
            'cookie': '${AuthService.oidcBindingCookieName}=$bindingValue1',
          },
        ),
      );
      expect(wrongCookie.statusCode, 401);

      // Start flow 3 with matching cookie + adult group -> 302 + session!
      oidcFixture.groups = const <String>['users', 'adults'];
      final login3 = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('https://uniseerr.example.com/api/v1/auth/oidc/login'),
        ),
      );
      final location3 = Uri.parse(login3.headers['location']!);
      final state3 = location3.queryParameters['state']!;
      oidcFixture.lastNonce = location3.queryParameters['nonce']!;
      final bindingValue3 = _extractCookieValue(
        login3.headers['set-cookie']!,
        AuthService.oidcBindingCookieName,
      );
      final success = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'https://uniseerr.example.com/api/v1/auth/oidc/callback?code=abc&state=$state3',
          ),
          headers: <String, String>{
            'cookie': '${AuthService.oidcBindingCookieName}=$bindingValue3',
          },
        ),
      );
      expect(success.statusCode, 302);
      final createdUser = app.database.getUserByOidcIdentity(
        issuer: oidcFixture.issuerUrl,
        subject: oidcFixture.subject,
      );
      expect(createdUser, isNotNull);
      expect(createdUser!.allowAdult, isTrue);

      // Add adult watch rule, then log in without 'adults' group -> revoked & auto-paused!
      app.database.createWatchRule(
        userId: createdUser.id,
        name: 'Adult Watch',
        mediaType: MediaType.manga,
        providerId: 'retail',
        query: 'test',
        isAdult: true,
      );
      oidcFixture.groups = const <String>['users'];
      final login4 = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('https://uniseerr.example.com/api/v1/auth/oidc/login'),
        ),
      );
      final location4 = Uri.parse(login4.headers['location']!);
      final state4 = location4.queryParameters['state']!;
      oidcFixture.lastNonce = location4.queryParameters['nonce']!;
      final bindingValue4 = _extractCookieValue(
        login4.headers['set-cookie']!,
        AuthService.oidcBindingCookieName,
      );
      final revoked = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'https://uniseerr.example.com/api/v1/auth/oidc/callback?code=def&state=$state4',
          ),
          headers: <String, String>{
            'cookie': '${AuthService.oidcBindingCookieName}=$bindingValue4',
          },
        ),
      );
      expect(revoked.statusCode, 302);
      final updatedUser = app.database.getUserById(createdUser.id)!;
      expect(updatedUser.allowAdult, isFalse);
      final rules = app.database.listWatchRules(userId: createdUser.id);
      expect(rules.single.enabled, isFalse);
      expect(rules.single.autoPaused, isTrue);
    });
  });

  group('Full Adult-Isolation Matrix', () {
    test('SFW user cannot access adult Discover, Search, Library, Watch Rules, Cover Proxy, or SFW Notification webhook', () async {
      final notificationsSent = <Map<String, Object?>>[];
      final mockNotifications = MockClient((request) async {
        notificationsSent.add(<String, Object?>{
          'url': request.url.toString(),
          'body': jsonDecode(request.body),
        });
        return http.Response('{"ok":true}', 200);
      });

      final mockTmdb = MockClient((request) async {
        final includeAdult = request.url.queryParameters['include_adult'];
        final results = <Map<String, Object?>>[
          <String, Object?>{
            'id': 100,
            'media_type': 'movie',
            'title': 'Safe Adventure',
            'adult': false,
            'poster_path': '/safe.jpg',
          },
          if (includeAdult == 'true')
            <String, Object?>{
              'id': 200,
              'media_type': 'movie',
              'title': 'Adult Secret',
              'adult': true,
              'poster_path': '/adult.jpg',
            },
        ];
        return http.Response(
          jsonEncode(<String, Object?>{'results': results}),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      });

      final database = UniseerrDatabase.inMemory();
      database
        ..setSetting('allowAdultContent', 'true')
        ..setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw')
        ..setSetting('adultWebhookUrl', 'https://hooks.example.com/adult');

      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          allowAdultContent: true,
        ),
        database: database,
        tmdbClient: TmdbClient(apiKey: 'test-tmdb-key', httpClient: mockTmdb),
        notificationHttpClient: mockNotifications,
        passwordHasher: _FakePasswordHasher(),
      );
      addTearDown(app.close);

      final admin = database.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
        passwordHash: 'fake\$x',
        allowAdult: true,
      );
      final sfwUser = database.createUser(
        username: 'sfwuser',
        displayName: 'SFW User',
        role: UserRole.user,
        allowAdult: false,
      );
      final adultKey =
          app.authService.createPersonalApiKey(
                user: admin,
                name: 'adult',
              )['key']
              as String;
      final sfwKey =
          app.authService.createPersonalApiKey(
                user: sfwUser,
                name: 'sfw',
              )['key']
              as String;

      // Seed adult + SFW library items and cover tokens.
      const adultId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'retail',
        externalId: 'RJ999999',
      );
      const sfwId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'anilist',
        externalId: '12345',
      );
      database
        ..upsertLibraryItem(
          id: adultId,
          title: 'Adult Library Work',
          isAdult: true,
        )
        ..upsertLibraryItem(
          id: sfwId,
          title: 'SFW Library Work',
          isAdult: false,
        );
      final adultCoverToken = await app.coverStore.storeCoverBytes(
        mediaId: adultId,
        isAdult: true,
        bytes: _validPngBytes,
      );
      final sfwCoverToken = await app.coverStore.storeCoverBytes(
        mediaId: sfwId,
        isAdult: false,
        bytes: _validPngBytes,
      );

      // 1. Discover & Search: adult user populates adult cache first; SFW user never sees it!
      final adultDiscover = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/discover?mediaType=movie'),
          headers: <String, String>{'x-api-key': adultKey},
        ),
      );
      expect(await adultDiscover.readAsString(), contains('Adult Secret'));

      final sfwDiscover = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/discover?mediaType=movie'),
          headers: <String, String>{'x-api-key': sfwKey},
        ),
      );
      final sfwDiscoverBody = await sfwDiscover.readAsString();
      expect(sfwDiscoverBody, contains('Safe Adventure'));
      expect(sfwDiscoverBody, isNot(contains('Adult Secret')));

      final adultSearch = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/search?query=secret'),
          headers: <String, String>{'x-api-key': adultKey},
        ),
      );
      expect(await adultSearch.readAsString(), contains('Adult Secret'));

      final sfwSearch = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/search?query=secret'),
          headers: <String, String>{'x-api-key': sfwKey},
        ),
      );
      expect(await sfwSearch.readAsString(), isNot(contains('Adult Secret')));

      // 2. Library: SFW user sees only SFW item.
      final sfwLibrary = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/library'),
          headers: <String, String>{'x-api-key': sfwKey},
        ),
      );
      final sfwLibraryBody = await sfwLibrary.readAsString();
      expect(sfwLibraryBody, contains('SFW Library Work'));
      expect(sfwLibraryBody, isNot(contains('Adult Library Work')));

      // 3. Cover Proxy: SFW user gets 403 on adult cover token, 200 + sandbox CSP on SFW cover token.
      final sfwAdultCover = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'http://localhost:8080/api/v1/covers/token/$adultCoverToken',
          ),
          headers: <String, String>{'x-api-key': sfwKey},
        ),
      );
      expect(sfwAdultCover.statusCode, 403);

      final sfwOkCover = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/covers/token/$sfwCoverToken'),
          headers: <String, String>{'x-api-key': sfwKey},
        ),
      );
      expect(sfwOkCover.statusCode, 200);
      expect(
        sfwOkCover.headers['content-security-policy'],
        "default-src 'none'; sandbox",
      );
      expect(sfwOkCover.headers['x-content-type-options'], 'nosniff');

      // 4. Watch Rules: SFW user gets 403 creating adult rule; admin creates adult rule then global disable auto-pauses it!
      final sfwCreateAdultRule = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8080/api/v1/watch-rules'),
          headers: <String, String>{
            'x-api-key': sfwKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{
            'name': 'Blocked Adult Rule',
            'mediaType': 'manga',
            'providerId': 'retail',
            'query': 'test',
            'isAdult': true,
          }),
        ),
      );
      expect(sfwCreateAdultRule.statusCode, 403);

      final adminRule = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8080/api/v1/watch-rules'),
          headers: <String, String>{
            'x-api-key': adultKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{
            'name': 'Admin Adult Rule',
            'mediaType': 'manga',
            'providerId': 'retail',
            'query': 'test',
            'isAdult': true,
          }),
        ),
      );
      expect(adminRule.statusCode, 201);

      // 5. Adult request notification routes ONLY to adult webhook (never SFW webhook!).
      final adultReq = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8080/api/v1/requests'),
          headers: <String, String>{
            'x-api-key': adultKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{
            'mediaType': 'manga',
            'providerId': 'retail',
            'externalId': 'RJ777777',
            'title': 'Adult Notification Test',
            'isAdult': true,
          }),
        ),
      );
      expect(adultReq.statusCode, 201);
      expect(notificationsSent, hasLength(1));
      expect(
        notificationsSent.single['url'],
        'https://hooks.example.com/adult',
      );

      // 6. Disabling server allowAdultContent auto-pauses all adult watch rules!
      final disableAdult = await app.handler(
        shelf.Request(
          'PATCH',
          Uri.parse('http://localhost:8080/api/v1/settings'),
          headers: <String, String>{
            'x-api-key': adultKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{'allowAdultContent': false}),
        ),
      );
      expect(disableAdult.statusCode, 200);
      final allRules = database.listWatchRules();
      expect(allRules.single.enabled, isFalse);
      expect(allRules.single.autoPaused, isTrue);
    });
  });

  group('Round 1 security regression coverage (H2, M1, M5, M6, L1)', () {
    test('AUTH_MODE=external respects externalAdminUsers/Groups and does not promote arbitrary first user', () async {
      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          authMode: AuthMode.external,
          trustedProxies: TrustedProxyPolicy.parse('10.0.0.0/8'),
          externalAdminUsers: const <String>{'boss'},
          externalAdminGroups: const <String>{'homelab-admins'},
        ),
        database: UniseerrDatabase.inMemory(),
        directHostResolver: (request) => request.headers['x-test-direct-ip'],
      );
      addTearDown(app.close);

      // First visitor without admin user/group stays 'user'.
      final visitor = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/auth/status'),
          headers: const <String, String>{
            'x-test-direct-ip': '10.0.0.5',
            'remote-user': 'alice',
            'remote-groups': 'readers, media',
          },
        ),
      );
      expect(visitor.statusCode, 200);
      final visitorJson =
          jsonDecode(await visitor.readAsString()) as Map<String, Object?>;
      expect((visitorJson['user'] as Map<String, Object?>)['role'], 'user');

      // User listed in EXTERNAL_ADMIN_USERS becomes 'admin'.
      final boss = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/auth/status'),
          headers: const <String, String>{
            'x-test-direct-ip': '10.0.0.5',
            'remote-user': 'Boss',
          },
        ),
      );
      expect(
        ((jsonDecode(await boss.readAsString()) as Map<String, Object?>)['user']
            as Map<String, Object?>)['role'],
        'admin',
      );

      // User in Remote-Groups matching EXTERNAL_ADMIN_GROUPS becomes 'admin', then demotes when removed.
      final groupAdmin = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/auth/status'),
          headers: const <String, String>{
            'x-test-direct-ip': '10.0.0.5',
            'remote-user': 'bob',
            'remote-groups': 'users, HOMELAB-ADMINS  extra',
          },
        ),
      );
      expect(
        ((jsonDecode(await groupAdmin.readAsString())
                as Map<String, Object?>)['user']
            as Map<String, Object?>)['role'],
        'admin',
      );
      final demotedBob = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/auth/status'),
          headers: const <String, String>{
            'x-test-direct-ip': '10.0.0.5',
            'remote-user': 'bob',
            'remote-groups': 'users',
          },
        ),
      );
      expect(
        ((jsonDecode(await demotedBob.readAsString())
                as Map<String, Object?>)['user']
            as Map<String, Object?>)['role'],
        'user',
      );
    });

    test('OIDC with oidcAdminGroups does not promote non-admin first user and forwards accessToken for at_hash check', () async {
      final now = DateTime.utc(2026, 12, 23, 20, 0);
      final oidcFixture = _SignedOidcFixture(
        issuerUrl: 'https://auth.example.com',
        clientId: 'uniseerr-client',
        clock: () => now,
      );
      final oidcClient = OidcClient(
        issuerUrl: oidcFixture.issuerUrl,
        clientId: oidcFixture.clientId,
        httpClient: oidcFixture.createMockClient(),
        clock: () => now,
      );
      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          authMode: AuthMode.oidc,
          publicBaseUrl: 'https://uniseerr.example.com',
          oidcIssuerUrl: oidcFixture.issuerUrl,
          oidcClientId: oidcFixture.clientId,
          oidcAdminGroups: const <String>{'admins'},
        ),
        database: UniseerrDatabase.inMemory(),
        oidcClient: oidcClient,
        clock: () => now,
      );
      addTearDown(() {
        app.close();
        oidcClient.close();
      });

      // Mismatched at_hash fails with 401 (proving accessToken is forwarded).
      oidcFixture
        ..groups = const <String>['users']
        ..forcedAtHash = 'invalid_at_hash_value';
      final badLogin = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('https://uniseerr.example.com/api/v1/auth/oidc/login'),
        ),
      );
      final badLoc = Uri.parse(badLogin.headers['location']!);
      oidcFixture.lastNonce = badLoc.queryParameters['nonce']!;
      final badBinding = _extractCookieValue(
        badLogin.headers['set-cookie']!,
        AuthService.oidcBindingCookieName,
      );
      final badCallback = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'https://uniseerr.example.com/api/v1/auth/oidc/callback?code=abc&state=${badLoc.queryParameters['state']}',
          ),
          headers: <String, String>{
            'cookie': '${AuthService.oidcBindingCookieName}=$badBinding',
          },
        ),
      );
      expect(badCallback.statusCode, 401);

      // Valid at_hash with first user NOT in 'admins' creates role='user'.
      final accessDigest = sha256
          .convert(ascii.encode('access-token-secret'))
          .bytes;
      oidcFixture.forcedAtHash = base64UrlEncode(
        accessDigest.sublist(0, accessDigest.length ~/ 2),
      ).replaceAll('=', '');
      final okLogin = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('https://uniseerr.example.com/api/v1/auth/oidc/login'),
        ),
      );
      final okLoc = Uri.parse(okLogin.headers['location']!);
      oidcFixture.lastNonce = okLoc.queryParameters['nonce']!;
      final okBinding = _extractCookieValue(
        okLogin.headers['set-cookie']!,
        AuthService.oidcBindingCookieName,
      );
      final okCallback = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'https://uniseerr.example.com/api/v1/auth/oidc/callback?code=abc&state=${okLoc.queryParameters['state']}',
          ),
          headers: <String, String>{
            'cookie': '${AuthService.oidcBindingCookieName}=$okBinding',
          },
        ),
      );
      expect(okCallback.statusCode, 302);
      final firstUser = app.database.getUserByOidcIdentity(
        issuer: oidcFixture.issuerUrl,
        subject: oidcFixture.subject,
      )!;
      expect(firstUser.role, UserRole.user);
    });

    test('RequestService validates coverUrl and ratchets isAdult from library, prior request, cover token, and instance', () async {
      final database = UniseerrDatabase.inMemory()
        ..setSetting('allowAdultContent', 'true');
      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          allowAdultContent: true,
        ),
        database: database,
      );
      addTearDown(app.close);

      final admin = database.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
        allowAdult: true,
      );
      final sfwUser = database.createUser(
        username: 'sfw',
        displayName: 'SFW',
        role: UserRole.user,
        allowAdult: false,
      );
      final adminKey =
          app.authService.createPersonalApiKey(user: admin, name: 'a')['key']
              as String;
      final sfwKey =
          app.authService.createPersonalApiKey(user: sfwUser, name: 's')['key']
              as String;

      // Invalid coverUrl values rejected with 400.
      for (final badCover in const <String>[
        'https://evil.example.com/tracker.png',
        '//evil.example.com/x.png',
        '/api/v1/covers/../../secret',
        '/api/v1/covers/token/abc?foo=bar',
      ]) {
        final badResp = await app.handler(
          shelf.Request(
            'POST',
            Uri.parse('http://localhost:8080/api/v1/requests'),
            headers: <String, String>{
              'x-api-key': adminKey,
              'content-type': 'application/json',
            },
            body: jsonEncode(<String, Object?>{
              'mediaType': 'movie',
              'providerId': 'tmdb',
              'externalId': '10',
              'title': 'Bad Cover',
              'isAdult': false,
              'coverUrl': badCover,
            }),
          ),
        );
        expect(badResp.statusCode, 400, reason: 'Expected 400 for $badCover');
      }

      // 1. Library item isAdult=true blocks SFW user spoofing isAdult=false.
      database.upsertLibraryItem(
        id: const CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'retail',
          externalId: 'RJ100001',
        ),
        title: 'Adult Lib',
        isAdult: true,
      );
      final libRatchet = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8080/api/v1/requests'),
          headers: <String, String>{
            'x-api-key': sfwKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{
            'mediaType': 'manga',
            'providerId': 'retail',
            'externalId': 'RJ100001',
            'title': 'Spoofed',
            'isAdult': false,
          }),
        ),
      );
      expect(libRatchet.statusCode, 403);

      // 2. Prior adult request ratchets new request to adult.
      database.createMediaRequest(
        mediaId: const CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'retail',
          externalId: 'RJ100002',
        ),
        title: 'Adult Prior',
        isAdult: true,
      );
      final priorReqRatchet = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8080/api/v1/requests'),
          headers: <String, String>{
            'x-api-key': sfwKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{
            'mediaType': 'manga',
            'providerId': 'retail',
            'externalId': 'RJ100002',
            'title': 'Spoofed Prior',
            'isAdult': false,
          }),
        ),
      );
      expect(priorReqRatchet.statusCode, 403);

      // 3. Adult cover token ratchets request to adult (403 for SFW, stored isAdult=true for admin).
      final adultToken = await app.coverStore.storeCoverBytes(
        mediaId: const CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'retail',
          externalId: 'RJ100003',
        ),
        isAdult: true,
        bytes: _validPngBytes,
      );
      final tokenRatchetSfw = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8080/api/v1/requests'),
          headers: <String, String>{
            'x-api-key': sfwKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{
            'mediaType': 'manga',
            'providerId': 'retail',
            'externalId': 'RJ100004',
            'title': 'Spoofed Token',
            'isAdult': false,
            'coverUrl': '/api/v1/covers/token/$adultToken',
          }),
        ),
      );
      expect(tokenRatchetSfw.statusCode, 403);

      final tokenRatchetAdmin = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8080/api/v1/requests'),
          headers: <String, String>{
            'x-api-key': adminKey,
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{
            'mediaType': 'manga',
            'providerId': 'retail',
            'externalId': 'RJ100004',
            'title': 'Admin Token Ratchet',
            'isAdult': false,
            'coverUrl': '/api/v1/covers/token/$adultToken',
          }),
        ),
      );
      expect(tokenRatchetAdmin.statusCode, 201);
      expect(
        (jsonDecode(await tokenRatchetAdmin.readAsString())
            as Map<String, Object?>)['isAdult'],
        isTrue,
      );
    });

    test('CoverStore sends instance auth headers, re-checks instance.isAdult, ratchets index load, and enforces LRU cap', () async {
      final seenHeaders = <String, Map<String, String>>{};
      final mockInternal = MockClient((request) async {
        seenHeaders[request.url.host] = request.headers;
        return http.Response.bytes(_validPngBytes, 200);
      });

      final database = UniseerrDatabase.inMemory()
        ..setSetting('allowAdultContent', 'true')
        ..createInstance(
          id: 'jf-1',
          kind: ServiceInstanceKind.jellyfin,
          name: 'Jellyfin',
          baseUrl: 'http://jellyfin:8096',
          apiKey: 'jf-secret-token',
          isAdult: false,
        )
        ..createInstance(
          id: 'komga-1',
          kind: ServiceInstanceKind.komga,
          name: 'Komga',
          baseUrl: 'http://komga:25600',
          apiKey: 'komga-secret-key',
          isAdult: false,
        );

      final integrationService = IntegrationService(
        database: database,
        httpClient: mockInternal,
      );
      final coverStore = CoverStore(
        configDir: tempDir.path,
        database: database,
        integrationService: integrationService,
        internalHttpClient: mockInternal,
        maxTokens: 3,
      );
      addTearDown(coverStore.close);

      final jfUrl = coverStore.registerCover(
        mediaId: const CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'jellyfin',
          externalId: 'm1',
        ),
        isAdult: false,
        instanceId: 'jf-1',
        remoteUrl: 'http://jellyfin:8096/Items/m1/Images/Primary',
      );
      final jfToken = jfUrl.split('/').last;
      await coverStore.fetchByToken(
        token: jfToken,
        serverAllowAdult: true,
        userAllowAdult: false,
      );
      expect(seenHeaders['jellyfin']?['x-emby-token'], 'jf-secret-token');

      final komgaUrl = coverStore.registerCover(
        mediaId: const CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'komga',
          externalId: 's1',
        ),
        isAdult: false,
        instanceId: 'komga-1',
        remoteUrl: 'http://komga:25600/api/v1/series/s1/thumbnail',
      );
      final komgaToken = komgaUrl.split('/').last;
      await coverStore.fetchByToken(
        token: komgaToken,
        serverAllowAdult: true,
        userAllowAdult: false,
      );
      expect(seenHeaders['komga']?['x-api-key'], 'komga-secret-key');

      // Flipping instance.isAdult=true blocks SFW fetch even for previously SFW token.
      database.updateInstance('jf-1', isAdult: true);
      await expectLater(
        () => coverStore.fetchByToken(
          token: jfToken,
          serverAllowAdult: true,
          userAllowAdult: false,
        ),
        throwsA(isA<ForbiddenError>()),
      );

      // LRU cap (maxTokens=3): order is [jfToken, komgaToken]. Registering
      // tmdb1 and tmdb2 evicts jfToken (oldest) while keeping komgaToken.
      coverStore.registerCover(
        mediaId: const CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '1',
        ),
        isAdult: false,
        remoteUrl: 'https://image.tmdb.org/t/p/w500/1.jpg',
      );
      coverStore.registerCover(
        mediaId: const CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '2',
        ),
        isAdult: false,
        remoteUrl: 'https://image.tmdb.org/t/p/w500/2.jpg',
      );
      await expectLater(
        () => coverStore.fetchByToken(
          token: jfToken,
          serverAllowAdult: true,
          userAllowAdult: true,
        ),
        throwsA(isA<NotFoundError>()),
      );
      final stillCached = await coverStore.fetchByToken(
        token: komgaToken,
        serverAllowAdult: true,
        userAllowAdult: true,
      );
      expect(stillCached.contentType, 'image/png');
      // Touching komgaToken moved it to MRU; adding 3 more evicts it.
      for (final id in const <String>['3', '4', '5']) {
        coverStore.registerCover(
          mediaId: CanonicalMediaId(
            mediaType: MediaType.movie,
            providerId: 'tmdb',
            externalId: id,
          ),
          isAdult: false,
          remoteUrl: 'https://image.tmdb.org/t/p/w500/$id.jpg',
        );
      }
      await expectLater(
        () => coverStore.fetchByToken(
          token: komgaToken,
          serverAllowAdult: true,
          userAllowAdult: true,
        ),
        throwsA(isA<NotFoundError>()),
      );

      // Reload index.json with adult entry followed by SFW entry for same canonicalKey -> stays adult.
      final reloadDir = Directory.systemTemp.createTempSync('uniseerr_idx_');
      addTearDown(() => reloadDir.deleteSync(recursive: true));
      final cacheDir = Directory(path.join(reloadDir.path, 'image_cache'))
        ..createSync(recursive: true);
      final adultTok = 'a' * 64;
      final sfwTok = 'b' * 64;
      File(path.join(cacheDir.path, 'index.json')).writeAsStringSync(
        jsonEncode(<String, Object?>{
          adultTok: <String, Object?>{
            'token': adultTok,
            'canonicalKey': 'manga:retail:RJ555555',
            'isAdult': true,
            'remoteUrl': 'https://$coverHost/adult.jpg',
          },
          sfwTok: <String, Object?>{
            'token': sfwTok,
            'canonicalKey': 'manga:retail:RJ555555',
            'isAdult': false,
            'remoteUrl': 'https://$coverHost/sfw.jpg',
          },
        }),
      );
      final reloadedStore = CoverStore(
        configDir: reloadDir.path,
        database: database,
        integrationService: integrationService,
      );
      addTearDown(reloadedStore.close);
      await expectLater(
        () => reloadedStore.fetchByCanonicalId(
          mediaId: const CanonicalMediaId(
            mediaType: MediaType.manga,
            providerId: 'retail',
            externalId: 'RJ555555',
          ),
          serverAllowAdult: true,
          userAllowAdult: false,
        ),
        throwsA(isA<ForbiddenError>()),
      );
    });

    test('WatchRuleService enforces owner allowAdult on update/run and filters matches by rule.providerId', () async {
      final mockTmdb = MockClient((request) async {
        return http.Response(
          jsonEncode(<String, Object?>{
            'results': <Map<String, Object?>>[
              <String, Object?>{
                'id': 1,
                'media_type': 'movie',
                'title': 'Match One',
                'adult': false,
              },
            ],
          }),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      });
      final database = UniseerrDatabase.inMemory()
        ..setSetting('allowAdultContent', 'true');
      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          allowAdultContent: true,
          anilistEnabled: false,
        ),
        database: database,
        tmdbClient: TmdbClient(apiKey: 'tmdb-key', httpClient: mockTmdb),
      );
      addTearDown(app.close);

      final admin = database.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
        allowAdult: true,
      );
      final user = database.createUser(
        username: 'member',
        displayName: 'Member',
        role: UserRole.user,
        allowAdult: false,
      );
      final rule = database.createWatchRule(
        userId: user.id,
        name: 'Member Adult Rule',
        mediaType: MediaType.manga,
        providerId: 'retail',
        query: 'test',
        isAdult: true,
        enabled: true,
      );

      // Admin with allowAdult=true cannot update or run an adult rule owned by SFW user.
      expect(
        () => app.watchRuleService.updateRule(
          actor: admin,
          serverAllowAdult: true,
          ruleId: rule.id,
          payload: <String, Object?>{'name': 'Renamed'},
        ),
        throwsA(isA<ForbiddenError>()),
      );
      await expectLater(
        () => app.watchRuleService.runRule(
          actor: admin,
          serverAllowAdult: true,
          ruleId: rule.id,
        ),
        throwsA(isA<ForbiddenError>()),
      );
      expect(database.getWatchRuleById(rule.id)!.autoPaused, isTrue);

      // SFW watch rule targeting 'anilist' never returns 'tmdb' results.
      final providerRule = database.createWatchRule(
        userId: admin.id,
        name: 'Provider Scoped',
        mediaType: MediaType.movie,
        providerId: 'anilist',
        query: 'match',
        isAdult: false,
      );
      final runResult = await app.watchRuleService.runRule(
        actor: admin,
        serverAllowAdult: true,
        ruleId: providerRule.id,
      );
      expect(runResult['matches'], isEmpty);
      expect(
        database.getWatchRuleById(providerRule.id)!.lastCheckedAt,
        isNotNull,
      );
    });

    test('OIDC setup gate blocks local setup without fallback and exposes status metadata', () async {
      final now = DateTime.utc(2026, 12, 23, 21, 30);
      final fixture = _SignedOidcFixture(
        issuerUrl: 'https://auth.example.com',
        clientId: 'uniseerr',
        clock: () => now,
      );
      final oidcClient = OidcClient(
        issuerUrl: 'https://auth.example.com',
        clientId: 'uniseerr',
        httpClient: fixture.createMockClient(),
        clock: () => now,
      );
      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          authMode: AuthMode.oidc,
          publicBaseUrl: 'https://uniseerr.example.com',
          oidcIssuerUrl: 'https://auth.example.com',
          oidcClientId: 'uniseerr',
          oidcProviderName: 'Authelia',
          oidcAutoLogin: true,
          oidcAdminGroups: const <String>{'admins'},
        ),
        database: UniseerrDatabase.inMemory(),
        passwordHasher: _FakePasswordHasher(),
        oidcClient: oidcClient,
        allowLocalFallback: false,
        clock: () => now,
      );
      addTearDown(app.close);

      final statusResp = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('https://uniseerr.example.com/api/v1/auth/status'),
        ),
      );
      expect(statusResp.statusCode, 200);
      final statusJson =
          jsonDecode(await statusResp.readAsString()) as Map<String, Object?>;
      expect(statusJson['oidcProviderName'], 'Authelia');
      expect(statusJson['oidcAutoLogin'], isTrue);
      expect(statusJson['oidcEnabled'], isTrue);
      expect(statusJson['allowLocalFallback'], isFalse);

      final blockedSetup = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('https://uniseerr.example.com/api/v1/auth/setup'),
          headers: const <String, String>{
            'origin': 'https://uniseerr.example.com',
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{
            'username': 'admin',
            'password': 'strong-password-123',
          }),
        ),
      );
      expect(blockedSetup.statusCode, 403);

      // OIDC demotion from admin -> user resets autoApprove to false.
      final startResp = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('https://uniseerr.example.com/api/v1/auth/oidc/login'),
        ),
      );
      final authUri = Uri.parse(startResp.headers['location']!);
      fixture
        ..lastNonce = authUri.queryParameters['nonce']!
        ..groups = const <String>['admins'];
      final firstCallback = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'https://uniseerr.example.com/api/v1/auth/oidc/callback'
            '?code=abc&state=${authUri.queryParameters['state']}',
          ),
          headers: <String, String>{
            'cookie': startResp.headers['set-cookie']!.split(';').first,
          },
        ),
      );
      expect(firstCallback.statusCode, 302);
      final createdUser = app.database.getUserByUsername('oidc-alice')!;
      expect(createdUser.role, UserRole.admin);
      expect(createdUser.autoApprove, isTrue);

      final secondStart = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('https://uniseerr.example.com/api/v1/auth/oidc/login'),
        ),
      );
      final secondAuthUri = Uri.parse(secondStart.headers['location']!);
      fixture
        ..lastNonce = secondAuthUri.queryParameters['nonce']!
        ..groups = const <String>['users'];
      final secondCallback = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'https://uniseerr.example.com/api/v1/auth/oidc/callback'
            '?code=def&state=${secondAuthUri.queryParameters['state']}',
          ),
          headers: <String, String>{
            'cookie': secondStart.headers['set-cookie']!.split(';').first,
          },
        ),
      );
      expect(secondCallback.statusCode, 302);
      final demotedUser = app.database.getUserByUsername('oidc-alice')!;
      expect(demotedUser.role, UserRole.user);
      expect(demotedUser.autoApprove, isFalse);
    });

    test('External proxy demotion resets autoApprove and SFW watch rule blocks adult search results', () async {
      final externalApp = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          authMode: AuthMode.external,
          trustedProxies: TrustedProxyPolicy.parse('10.0.0.1'),
          externalAdminGroups: const <String>{'admins'},
        ),
        database: UniseerrDatabase.inMemory(),
        directHostResolver: (_) => '10.0.0.1',
      );
      addTearDown(externalApp.close);

      final promoted = externalApp.authService.requireAuth(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/auth/status'),
          headers: const <String, String>{
            'remote-user': 'proxy-alice',
            'remote-groups': 'admins',
          },
        ),
      );
      expect(promoted.user.role, UserRole.admin);
      expect(promoted.user.autoApprove, isTrue);

      final demoted = externalApp.authService.requireAuth(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/auth/status'),
          headers: const <String, String>{
            'remote-user': 'proxy-alice',
            'remote-groups': 'users',
          },
        ),
      );
      expect(demoted.user.role, UserRole.user);
      expect(demoted.user.autoApprove, isFalse);

      // M3: SFW watch rule run by adult user passes userAllowAdult: false.
      final seenIncludeAdult = <String?>[];
      final mockTmdb = MockClient((request) async {
        seenIncludeAdult.add(request.url.queryParameters['include_adult']);
        final allowAdult =
            request.url.queryParameters['include_adult'] == 'true';
        return http.Response(
          jsonEncode(<String, Object?>{
            'results': <Map<String, Object?>>[
              <String, Object?>{
                'id': 10,
                'media_type': 'movie',
                'title': 'SFW Hit',
                'adult': false,
              },
              if (allowAdult)
                <String, Object?>{
                  'id': 20,
                  'media_type': 'movie',
                  'title': 'Adult Hit',
                  'adult': true,
                },
            ],
          }),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      });
      final ruleDb = UniseerrDatabase.inMemory()
        ..setSetting('allowAdultContent', 'true');
      final ruleApp = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          allowAdultContent: true,
          anilistEnabled: false,
        ),
        database: ruleDb,
        tmdbClient: TmdbClient(apiKey: 'tmdb-key', httpClient: mockTmdb),
      );
      addTearDown(ruleApp.close);
      final adultUser = ruleDb.createInitialAdmin(
        username: 'adult-admin',
        displayName: 'Adult Admin',
        allowAdult: true,
      );
      final sfwRule = ruleDb.createWatchRule(
        userId: adultUser.id,
        name: 'SFW Rule',
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        query: 'hit',
        maxPages: 1,
        isAdult: false,
      );
      final runResult = await ruleApp.watchRuleService.runRule(
        actor: adultUser,
        serverAllowAdult: true,
        ruleId: sfwRule.id,
      );
      expect(seenIncludeAdult, contains('false'));
      expect(seenIncludeAdult, isNot(contains('true')));
      final matches = runResult['matches'] as List;
      expect(matches, hasLength(1));
      expect((matches.single as Map)['externalId'], '10');
    });
  });

  group('Round 3 CoverStore local media ratchet regressions (R3-M3)', () {
    test('fetchByToken blocks SFW and ratchets once canonical media is adult in library, requests, or another cover entry', () async {
      final mockPublic = MockClient(
        (request) async => http.Response.bytes(_validPngBytes, 200),
      );
      final database = UniseerrDatabase.inMemory()
        ..setSetting('allowAdultContent', 'true');
      final integrationService = IntegrationService(database: database);
      final coverStore = CoverStore(
        configDir: tempDir.path,
        database: database,
        integrationService: integrationService,
        publicHttpClient: mockPublic,
      );
      addTearDown(coverStore.close);

      // 1. Marked adult in library_items after SFW token registration.
      const libMediaId = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '901',
      );
      final libToken = coverStore
          .registerCover(
            mediaId: libMediaId,
            isAdult: false,
            remoteUrl: 'https://image.tmdb.org/t/p/w500/901.jpg',
          )
          .split('/')
          .last;
      database.upsertLibraryItem(
        id: libMediaId,
        title: 'Library Ratchet',
        isAdult: true,
      );
      await expectLater(
        () => coverStore.fetchByToken(
          token: libToken,
          serverAllowAdult: true,
          userAllowAdult: false,
        ),
        throwsA(isA<ForbiddenError>()),
      );
      expect(coverStore.isTokenAdult(libToken), isTrue);

      // 2. Marked adult in media_requests after SFW token registration.
      const reqMediaId = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '902',
      );
      final reqToken = coverStore
          .registerCover(
            mediaId: reqMediaId,
            isAdult: false,
            remoteUrl: 'https://image.tmdb.org/t/p/w500/902.jpg',
          )
          .split('/')
          .last;
      database.createMediaRequest(
        mediaId: reqMediaId,
        title: 'Request Ratchet',
        isAdult: true,
      );
      await expectLater(
        () => coverStore.fetchByToken(
          token: reqToken,
          serverAllowAdult: true,
          userAllowAdult: false,
        ),
        throwsA(isA<ForbiddenError>()),
      );
      expect(coverStore.isTokenAdult(reqToken), isTrue);

      // 3. Marked adult via another cover entry for the same canonical media.
      const siblingMediaId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'retail',
        externalId: 'RJ903',
      );
      final sfwSiblingToken = coverStore
          .registerCover(
            mediaId: siblingMediaId,
            isAdult: false,
            remoteUrl: 'https://$coverHost/sfw-903.jpg',
          )
          .split('/')
          .last;
      coverStore.registerCover(
        mediaId: siblingMediaId,
        isAdult: true,
        remoteUrl: 'https://$coverHost/adult-903.jpg',
      );
      await expectLater(
        () => coverStore.fetchByToken(
          token: sfwSiblingToken,
          serverAllowAdult: true,
          userAllowAdult: false,
        ),
        throwsA(isA<ForbiddenError>()),
      );
      expect(coverStore.isTokenAdult(sfwSiblingToken), isTrue);

      // 4. fetchByCanonicalId returns 403 when isMediaAdult(mediaId) is true via flipped instance.
      database.createInstance(
        id: 'komga-flip',
        kind: ServiceInstanceKind.komga,
        name: 'Komga Flip',
        baseUrl: 'http://komga-flip:25600',
        apiKey: 'secret',
        isAdult: false,
      );
      const flippedMediaId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'komga',
        externalId: 'series-904',
      );
      // Register an instance-backed token first, then an unrelated SFW CDN token.
      coverStore.registerCover(
        mediaId: flippedMediaId,
        isAdult: false,
        instanceId: 'komga-flip',
        remoteUrl: 'http://komga-flip:25600/api/v1/series/series-904/thumbnail',
      );
      coverStore.registerCover(
        mediaId: flippedMediaId,
        isAdult: false,
        remoteUrl: 'https://$coverHost/cdn-904.jpg',
      );
      database.updateInstance('komga-flip', isAdult: true);
      expect(coverStore.isMediaAdult(flippedMediaId), isTrue);
      await expectLater(
        () => coverStore.fetchByCanonicalId(
          mediaId: flippedMediaId,
          serverAllowAdult: true,
          userAllowAdult: false,
        ),
        throwsA(isA<ForbiddenError>()),
      );
    });
  });

  group(
    'Round 4 CoverStore canonical ratchet & instance flip regressions (R4-L2)',
    () {
      test('isTokenAdult checks canonical media, fetchByCanonicalId persists ratchet on 403, and PATCH instance isAdult ratchets tokens', () async {
        final database = UniseerrDatabase.inMemory()
          ..setSetting('allowAdultContent', 'true');
        final app = UniseerrApp.create(
          config: UniseerrConfig(
            configDir: tempDir.path,
            allowAdultContent: true,
          ),
          database: database,
        );
        addTearDown(app.close);

        final admin = database.createInitialAdmin(
          username: 'admin',
          displayName: 'Admin',
          allowAdult: true,
        );
        final adminKey =
            app.authService.createPersonalApiKey(user: admin, name: 'a')['key']
                as String;

        // 1. isTokenAdult returns true for a SFW token whose canonical media is later marked adult.
        const mediaId = CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '950',
        );
        final sfwToken = app.coverStore
            .registerCover(
              mediaId: mediaId,
              isAdult: false,
              remoteUrl: 'https://image.tmdb.org/t/p/w500/950.jpg',
            )
            .split('/')
            .last;
        expect(app.coverStore.isTokenAdult(sfwToken), isFalse);
        database.upsertLibraryItem(
          id: mediaId,
          title: 'Ratcheted Later',
          isAdult: true,
        );
        expect(app.coverStore.isTokenAdult(sfwToken), isTrue);

        // 2. fetchByCanonicalId persists ratchet on 403 even if the adult instance is later deleted.
        database.createInstance(
          id: 'komga-temp',
          kind: ServiceInstanceKind.komga,
          name: 'Komga Temp',
          baseUrl: 'http://komga-temp:25600',
          apiKey: 'secret',
          isAdult: false,
        );
        const persistMediaId = CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'komga',
          externalId: 'series-951',
        );
        final instanceToken = app.coverStore
            .registerCover(
              mediaId: persistMediaId,
              isAdult: false,
              instanceId: 'komga-temp',
              remoteUrl:
                  'http://komga-temp:25600/api/v1/series/series-951/thumbnail',
            )
            .split('/')
            .last;
        final cdnToken = app.coverStore
            .registerCover(
              mediaId: persistMediaId,
              isAdult: false,
              remoteUrl: 'https://$coverHost/cdn-951.jpg',
            )
            .split('/')
            .last;
        database.updateInstance('komga-temp', isAdult: true);
        await expectLater(
          () => app.coverStore.fetchByCanonicalId(
            mediaId: persistMediaId,
            serverAllowAdult: true,
            userAllowAdult: false,
          ),
          throwsA(isA<ForbiddenError>()),
        );
        database.deleteInstance('komga-temp');
        expect(app.coverStore.isTokenAdult(instanceToken), isTrue);
        expect(app.coverStore.isTokenAdult(cdnToken), isTrue);
        expect(app.coverStore.isCanonicalMediaAdult(persistMediaId), isTrue);

        // 3. PATCH /api/v1/instances/{id} transitioning isAdult false -> true ratchets tokens.
        database.createInstance(
          id: 'komga-patch',
          kind: ServiceInstanceKind.komga,
          name: 'Komga Patch',
          baseUrl: 'http://komga-patch:25600',
          apiKey: 'secret',
          isAdult: false,
        );
        const patchMediaId = CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'komga',
          externalId: 'series-952',
        );
        final patchedToken = app.coverStore
            .registerCover(
              mediaId: patchMediaId,
              isAdult: false,
              instanceId: 'komga-patch',
              remoteUrl:
                  'http://komga-patch:25600/api/v1/series/series-952/thumbnail',
            )
            .split('/')
            .last;
        expect(app.coverStore.isTokenAdult(patchedToken), isFalse);

        final patchResp = await app.handler(
          shelf.Request(
            'PATCH',
            Uri.parse('http://localhost:8080/api/v1/instances/komga-patch'),
            headers: <String, String>{
              'x-api-key': adminKey,
              'content-type': 'application/json',
            },
            body: jsonEncode(<String, Object?>{'isAdult': true}),
          ),
        );
        expect(patchResp.statusCode, 200);
        database.deleteInstance('komga-patch');
        expect(app.coverStore.isTokenAdult(patchedToken), isTrue);
      });
    },
  );

  group('Round 5 CoverStore concurrent ratchet regressions (R5-M1)', () {
    test('fetchByToken re-checks adult status after download and preserves adult flag monotonically', () async {
      final downloadStarted = Completer<void>();
      final releaseDownload = Completer<void>();
      final mockPublic = MockClient((request) async {
        if (!downloadStarted.isCompleted) {
          downloadStarted.complete();
        }
        await releaseDownload.future;
        return http.Response.bytes(_validPngBytes, 200);
      });
      final database = UniseerrDatabase.inMemory()
        ..setSetting('allowAdultContent', 'true');
      final integrationService = IntegrationService(database: database);
      final coverStore = CoverStore(
        configDir: tempDir.path,
        database: database,
        integrationService: integrationService,
        publicHttpClient: mockPublic,
      );
      addTearDown(coverStore.close);

      const mediaId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'retail',
        externalId: 'RJ995001',
      );
      final token = coverStore
          .registerCover(
            mediaId: mediaId,
            isAdult: false,
            remoteUrl: 'https://$coverHost/rj995001.jpg',
          )
          .split('/')
          .last;
      expect(coverStore.isTokenAdult(token), isFalse);

      final fetchFuture = coverStore.fetchByToken(
        token: token,
        serverAllowAdult: true,
        userAllowAdult: false,
      );

      // Wait until the upstream fetch is in flight, then ratchet the media/token adult.
      await downloadStarted.future;
      database.upsertLibraryItem(
        id: mediaId,
        title: 'Concurrently Ratcheted',
        isAdult: true,
      );
      coverStore.ratchetCanonicalMediaAdult(mediaId);
      expect(coverStore.isTokenAdult(token), isTrue);

      releaseDownload.complete();

      await expectLater(
        fetchFuture,
        throwsA(
          isA<ForbiddenError>().having(
            (error) => error.code,
            'code',
            'adult_policy_denied',
          ),
        ),
      );
      expect(coverStore.isTokenAdult(token), isTrue);

      // Re-storing SFW bytes for an already-adult inline token must not downgrade it.
      const inlineMediaId = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '995002',
      );
      final inlineToken = await coverStore.storeCoverBytes(
        mediaId: inlineMediaId,
        isAdult: true,
        bytes: _validPngBytes,
      );
      expect(coverStore.isTokenAdult(inlineToken), isTrue);
      await coverStore.storeCoverBytes(
        mediaId: inlineMediaId,
        isAdult: false,
        bytes: _validPngBytes,
      );
      expect(coverStore.isTokenAdult(inlineToken), isTrue);
    });
  });
}
