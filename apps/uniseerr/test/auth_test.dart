import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as path;
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr/uniseerr.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';

Future<void> main() async {
  late Directory tempDir;

  setUp(() {
    tempDir = createPackageTestTempDir('uniseerr_auth_test_');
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

  group('Local auth, CSRF, API keys, and Swagger UI security', () {
    test('setup, login, logout, personal API keys, query-key rejection, CSRF, and 415', () async {
      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          staticDir: path.join(tempDir.path, 'static'),
          publicBaseUrl: 'https://uniseerr.example.com',
        ),
        database: UniseerrDatabase.inMemory(),
        passwordHasher: FakePasswordHasher(),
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
      final sessionToken = extractCookieValue(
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
      final oidcFixture = SignedOidcFixture(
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
      final bindingValue1 = extractCookieValue(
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
      final bindingValue3 = extractCookieValue(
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
      final bindingValue4 = extractCookieValue(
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

  group('External proxy and OIDC group/setup policies', () {
    test('AUTH_MODE=external respects externalAdminUsers/Groups and does not promote arbitrary first user', () async {
      final app = UniseerrApp.create(
        config: UniseerrConfig(
          configDir: tempDir.path,
          authMode: AuthMode.external,
          trustedProxies: TrustedProxyPolicy.parse('10.0.0.0/8'),
          externalAdminUsers: const <String>{'boss'},
          externalAdminGroups: const <String>{'Home Admins', 'homelab-admins'},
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

      // Space-only separation does NOT grant admin privileges.
      final spaceOnly = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/auth/status'),
          headers: const <String, String>{
            'x-test-direct-ip': '10.0.0.5',
            'remote-user': 'carol',
            'remote-groups': 'users HOMELAB-ADMINS extra',
          },
        ),
      );
      expect(
        ((jsonDecode(await spaceOnly.readAsString())
                as Map<String, Object?>)['user']
            as Map<String, Object?>)['role'],
        'user',
      );

      // Comma-separated group name containing spaces grants admin.
      final spacedGroupAdmin = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8080/api/v1/auth/status'),
          headers: const <String, String>{
            'x-test-direct-ip': '10.0.0.5',
            'remote-user': 'dave',
            'remote-groups': 'Home Admins, Media Users',
          },
        ),
      );
      expect(
        ((jsonDecode(await spacedGroupAdmin.readAsString())
                as Map<String, Object?>)['user']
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
            'remote-groups': 'users, HOMELAB-ADMINS, extra',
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
      final oidcFixture = SignedOidcFixture(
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
      final badBinding = extractCookieValue(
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
      final okBinding = extractCookieValue(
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

    test('OIDC setup gate blocks local setup without fallback and exposes status metadata', () async {
      final now = DateTime.utc(2026, 12, 23, 21, 30);
      final fixture = SignedOidcFixture(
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
        passwordHasher: FakePasswordHasher(),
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
        AuthRequestContext(
          uri: Uri.parse('http://localhost:8080/api/v1/auth/status'),
          headersAll: const <String, List<String>>{
            'remote-user': <String>['proxy-alice'],
            'remote-groups': <String>['admins'],
          },
          remoteAddress: '10.0.0.1',
        ),
      );
      expect(promoted.user.role, UserRole.admin);
      expect(promoted.user.autoApprove, isTrue);

      final demoted = externalApp.authService.requireAuth(
        AuthRequestContext(
          uri: Uri.parse('http://localhost:8080/api/v1/auth/status'),
          headersAll: const <String, List<String>>{
            'remote-user': <String>['proxy-alice'],
            'remote-groups': <String>['users'],
          },
          remoteAddress: '10.0.0.1',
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

    test(
      'OIDC group allowlist, admin, and adult matching is case-insensitive',
      () async {
        final now = DateTime.utc(2026, 12, 23, 22, 0);
        final fixture = SignedOidcFixture(
          issuerUrl: 'https://auth.example.com',
          clientId: 'uniseerr-client',
          clock: () => now,
        );
        final oidcClient = OidcClient(
          issuerUrl: fixture.issuerUrl,
          clientId: fixture.clientId,
          httpClient: fixture.createMockClient(),
          clock: () => now,
        );
        final config = UniseerrConfig.fromEnvironment(<String, String>{
          'CONFIG_DIR': tempDir.path,
          'AUTH_MODE': 'oidc',
          'PUBLIC_BASE_URL': 'https://uniseerr.example.com',
          'OIDC_ISSUER_URL': fixture.issuerUrl,
          'OIDC_CLIENT_ID': fixture.clientId,
          'OIDC_ALLOWED_GROUPS': '  Media Users , Home Admins  ',
          'OIDC_ADMIN_GROUPS': 'Home Admins',
          'OIDC_ADULT_GROUPS': 'Adult Members',
        });
        expect(config.oidcAllowedGroups, <String>{
          'media users',
          'home admins',
        });
        expect(config.oidcAdminGroups, <String>{'home admins'});
        expect(config.oidcAdultGroups, <String>{'adult members'});

        final app = UniseerrApp.create(
          config: config,
          database: UniseerrDatabase.inMemory(),
          oidcClient: oidcClient,
          clock: () => now,
        );
        addTearDown(() {
          app.close();
          oidcClient.close();
        });

        fixture.groups = const <String>['  HOME admins ', 'ADULT MEMBERS'];
        final startResp = await app.handler(
          shelf.Request(
            'GET',
            Uri.parse('https://uniseerr.example.com/api/v1/auth/oidc/login'),
          ),
        );
        final authUri = Uri.parse(startResp.headers['location']!);
        fixture.lastNonce = authUri.queryParameters['nonce']!;
        final binding = extractCookieValue(
          startResp.headers['set-cookie']!,
          AuthService.oidcBindingCookieName,
        );
        final callback = await app.handler(
          shelf.Request(
            'GET',
            Uri.parse(
              'https://uniseerr.example.com/api/v1/auth/oidc/callback'
              '?code=abc&state=${authUri.queryParameters['state']}',
            ),
            headers: <String, String>{
              'cookie': '${AuthService.oidcBindingCookieName}=$binding',
            },
          ),
        );
        expect(callback.statusCode, 302);
        final user = app.database.getUserByOidcIdentity(
          issuer: fixture.issuerUrl,
          subject: fixture.subject,
        )!;
        expect(user.role, UserRole.admin);
        expect(user.allowAdult, isTrue);
      },
    );
  });
}
