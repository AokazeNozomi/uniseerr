import 'dart:convert';
import 'dart:io';

import 'package:phonarr_core/phonarr_core.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

final class _FakePasswordHasher implements PasswordHasher {
  @override
  Future<String> hash(String password) async =>
      'fake:${sha256Hex('salt:$password')}';

  @override
  Future<bool> verify(String password, String encodedHash) async =>
      constantTimeEqualsString(
        encodedHash,
        'fake:${sha256Hex('salt:$password')}',
      );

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

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('phonarr_auth_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  PhonarrConfig buildConfig({
    AuthMode authMode = AuthMode.local,
    String? trustedProxies,
    String? publicBaseUrl,
    String? apiKey = 'test-master-api-key-123456',
  }) {
    return PhonarrConfig(
      configDir: '${tempDir.path}/config',
      dataDir: '${tempDir.path}/data',
      asmrDir: '${tempDir.path}/data/media/asmr',
      doujinshiDir: '${tempDir.path}/data/doujinshi',
      authMode: authMode,
      trustedProxies: trustedProxies,
      publicBaseUrl: publicBaseUrl,
      apiKey: apiKey,
      runnerToken: 'secret-runner-token-xyz',
      jellyfinApiKey: 'secret-jellyfin-key',
      keigosubApiKey: 'secret-keigosub-key',
      prowlarrApiKey: 'secret-prowlarr-key',
      sabnzbdApiKey: 'secret-sabnzbd-key',
      qbittorrentPassword: 'secret-qb-password',
      webhookSecret: 'secret-webhook-hmac',
    );
  }

  shelf.Request jsonRequest(
    String method,
    String pathAndQuery, {
    Map<String, Object?>? body,
    Map<String, String> headers = const <String, String>{},
  }) {
    return shelf.Request(
      method,
      Uri.parse('http://localhost:8090$pathAndQuery'),
      headers: <String, String>{
        'origin': 'http://localhost:8090',
        'content-type': 'application/json',
        ...headers,
      },
      body: body == null ? null : jsonEncode(body),
    );
  }

  group('PhonarrConfig redaction', () {
    test('toRedactedSummary never exposes configured secrets', () {
      final config = buildConfig();
      final summary = jsonEncode(config.toRedactedSummary());
      expect(summary, isNot(contains('test-master-api-key-123456')));
      expect(summary, isNot(contains('secret-runner-token-xyz')));
      expect(summary, isNot(contains('secret-jellyfin-key')));
      expect(summary, isNot(contains('secret-keigosub-key')));
      expect(summary, isNot(contains('secret-prowlarr-key')));
      expect(summary, isNot(contains('secret-sabnzbd-key')));
      expect(summary, isNot(contains('secret-qb-password')));
      expect(summary, isNot(contains('secret-webhook-hmac')));
      expect(config.toRedactedSummary()['apiKeyConfigured'], isTrue);
      expect(
        config.toRedactedSummary().containsKey('jpProxyConfigured'),
        isFalse,
      );
    });
  });

  group('Local auth lifecycle', () {
    test('setup, login, protected access, and logout', () async {
      final app = PhonarrApp.create(
        config: buildConfig(),
        database: PhonarrDatabase.inMemory(),
        passwordHasher: _FakePasswordHasher(),
      );
      addTearDown(app.close);

      final initialStatus = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8090/api/v1/auth/status'),
        ),
      );
      expect(initialStatus.statusCode, 200);
      final statusJson = jsonDecode(
        await initialStatus.readAsString(),
      ) as Map<String, Object?>;
      expect(statusJson['setupRequired'], isTrue);
      expect(statusJson['authenticated'], isFalse);

      final setupResponse = await app.handler(
        jsonRequest(
          'POST',
          '/api/v1/auth/setup',
          body: const <String, Object?>{
            'username': 'admin',
            'password': 'correct horse battery staple',
          },
        ),
      );
      expect(setupResponse.statusCode, 201);
      final setCookie = setupResponse.headers['set-cookie']!;
      expect(setCookie, contains('HttpOnly'));
      expect(setCookie, contains('SameSite=Lax'));
      final cookiePair = setCookie.split(';').first;

      // Duplicate setup must return 409 Conflict.
      final duplicateSetup = await app.handler(
        jsonRequest(
          'POST',
          '/api/v1/auth/setup',
          body: const <String, Object?>{
            'username': 'other',
            'password': 'another long password',
          },
        ),
      );
      expect(duplicateSetup.statusCode, 409);

      // Authenticated access succeeds with session cookie.
      final protectedOk = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8090/api/v1/system/status'),
          headers: <String, String>{'cookie': cookiePair},
        ),
      );
      expect(protectedOk.statusCode, 200);

      // Logout revokes session.
      final logoutResponse = await app.handler(
        jsonRequest(
          'POST',
          '/api/v1/auth/logout',
          headers: <String, String>{'cookie': cookiePair},
        ),
      );
      expect(logoutResponse.statusCode, 200);

      final afterLogout = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8090/api/v1/system/status'),
          headers: <String, String>{'cookie': cookiePair},
        ),
      );
      expect(afterLogout.statusCode, 401);

      // Wrong password fails 401; correct password succeeds 200.
      final badLogin = await app.handler(
        jsonRequest(
          'POST',
          '/api/v1/auth/login',
          body: const <String, Object?>{
            'username': 'admin',
            'password': 'wrong-password-12345',
          },
        ),
      );
      expect(badLogin.statusCode, 401);

      final goodLogin = await app.handler(
        jsonRequest(
          'POST',
          '/api/v1/auth/login',
          body: const <String, Object?>{
            'username': 'admin',
            'password': 'correct horse battery staple',
          },
        ),
      );
      expect(goodLogin.statusCode, 200);
    });

    test('rate limits repeated login attempts with 429', () async {
      final app = PhonarrApp.create(
        config: buildConfig(),
        database: PhonarrDatabase.inMemory(),
        passwordHasher: _FakePasswordHasher(),
        rateLimiter: BoundedRateLimiter(
          maxRequests: 2,
          window: const Duration(minutes: 1),
          normalizeIpKeys: true,
        ),
        directHostResolver: (_) => '198.51.100.10',
      );
      addTearDown(app.close);

      for (var i = 0; i < 2; i++) {
        final response = await app.handler(
          jsonRequest(
            'POST',
            '/api/v1/auth/login',
            body: const <String, Object?>{
              'username': 'admin',
              'password': 'wrong-password',
            },
          ),
        );
        expect(response.statusCode, 401);
      }

      final limited = await app.handler(
        jsonRequest(
          'POST',
          '/api/v1/auth/login',
          body: const <String, Object?>{
            'username': 'admin',
            'password': 'wrong-password',
          },
        ),
      );
      expect(limited.statusCode, 429);
    });
  });

  group('External proxy auth fail-closed invariants', () {
    test('rejects invalid TRUSTED_PROXIES configuration with 401', () async {
      final app = PhonarrApp.create(
        config: buildConfig(
          authMode: AuthMode.external,
          trustedProxies: '10.0.0.0/8, not-a-cidr',
        ),
        database: PhonarrDatabase.inMemory(),
        directHostResolver: (_) => '10.0.0.5',
      );
      addTearDown(app.close);

      final response = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8090/api/v1/system/status'),
          headers: const <String, String>{'remote-user': 'alice'},
        ),
      );
      expect(response.statusCode, 401);
    });

    test('rejects empty TRUSTED_PROXIES and untrusted peers', () async {
      final unconfigured = PhonarrApp.create(
        config: buildConfig(authMode: AuthMode.external, trustedProxies: null),
        database: PhonarrDatabase.inMemory(),
        directHostResolver: (_) => '10.0.0.5',
      );
      addTearDown(unconfigured.close);

      final unconfiguredResponse = await unconfigured.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8090/api/v1/system/status'),
          headers: const <String, String>{'remote-user': 'alice'},
        ),
      );
      expect(unconfiguredResponse.statusCode, 401);

      final configured = PhonarrApp.create(
        config: buildConfig(
          authMode: AuthMode.external,
          trustedProxies: '10.0.0.0/24',
        ),
        database: PhonarrDatabase.inMemory(),
        directHostResolver: (_) => '192.168.1.99',
      );
      addTearDown(configured.close);

      final untrustedPeerResponse = await configured.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8090/api/v1/system/status'),
          headers: const <String, String>{'remote-user': 'alice'},
        ),
      );
      expect(untrustedPeerResponse.statusCode, 401);
    });

    test('accepts trusted peer with Remote-User and rejects missing header', () async {
      final app = PhonarrApp.create(
        config: buildConfig(
          authMode: AuthMode.external,
          trustedProxies: '10.0.0.0/24',
        ),
        database: PhonarrDatabase.inMemory(),
        directHostResolver: (_) => '10.0.0.12',
      );
      addTearDown(app.close);

      final missingUser = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8090/api/v1/system/status'),
        ),
      );
      expect(missingUser.statusCode, 401);

      final valid = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8090/api/v1/system/status'),
          headers: const <String, String>{'remote-user': 'alice'},
        ),
      );
      expect(valid.statusCode, 200);

      // X-Forwarded-User fallback is disabled (must fail closed).
      final forwardedUserOnly = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8090/api/v1/system/status'),
          headers: const <String, String>{'x-forwarded-user': 'alice'},
        ),
      );
      expect(forwardedUserOnly.statusCode, 401);

      // Comma-joined, empty, and multiple Remote-User header lines fail closed.
      for (final badHeaders in <Map<String, Object>>[
        const <String, Object>{'remote-user': 'alice, bob'},
        const <String, Object>{'remote-user': '   '},
        const <String, Object>{
          'remote-user': <String>['alice', 'bob'],
        },
        const <String, Object>{'remote-user': 'alice\x00bob'},
      ]) {
        final rejected = await app.handler(
          shelf.Request(
            'GET',
            Uri.parse('http://localhost:8090/api/v1/system/status'),
            headers: badHeaders,
          ),
        );
        expect(rejected.statusCode, 401, reason: 'headers=$badHeaders');
      }
    });
  });

  group('PUBLIC_BASE_URL and flattened X-Forwarded-Proto', () {
    test(
      'uses PUBLIC_BASE_URL for CSRF origin check and flattens forwarded proto',
      () async {
        final app = PhonarrApp.create(
          config: buildConfig(
            trustedProxies: '10.0.0.0/24',
            publicBaseUrl: 'https://phonarr.example.com',
          ),
          database: PhonarrDatabase.inMemory(),
          passwordHasher: _FakePasswordHasher(),
          directHostResolver: (_) => '10.0.0.10',
        );
        addTearDown(app.close);

        final wrongOrigin = await app.handler(
          shelf.Request(
            'POST',
            Uri.parse('http://localhost:8090/api/v1/auth/setup'),
            headers: const <String, String>{
              'origin': 'http://localhost:8090',
              'content-type': 'application/json',
            },
            body: jsonEncode(const <String, Object?>{
              'username': 'admin',
              'password': 'very strong password 123',
            }),
          ),
        );
        expect(wrongOrigin.statusCode, 403);

        final setupHttps = await app.handler(
          shelf.Request(
            'POST',
            Uri.parse('http://localhost:8090/api/v1/auth/setup'),
            headers: const <String, Object>{
              'origin': 'https://phonarr.example.com',
              'content-type': 'application/json',
              'x-forwarded-proto': <String>['http', 'https'],
            },
            body: jsonEncode(const <String, Object?>{
              'username': 'admin',
              'password': 'very strong password 123',
            }),
          ),
        );
        expect(setupHttps.statusCode, 201);
        expect(setupHttps.headers['set-cookie'], contains('Secure'));

        final loginHttp = await app.handler(
          shelf.Request(
            'POST',
            Uri.parse('http://localhost:8090/api/v1/auth/login'),
            headers: const <String, Object>{
              'origin': 'https://phonarr.example.com',
              'content-type': 'application/json',
              'x-forwarded-proto': <String>['https', 'http'],
            },
            body: jsonEncode(const <String, Object?>{
              'username': 'admin',
              'password': 'very strong password 123',
            }),
          ),
        );
        expect(loginHttp.statusCode, 200);
        expect(loginHttp.headers['set-cookie'], isNot(contains('Secure')));

        // Without x-forwarded-proto, an HTTPS PUBLIC_BASE_URL marks cookie Secure (L1).
        final loginNoProtoHeader = await app.handler(
          shelf.Request(
            'POST',
            Uri.parse('http://localhost:8090/api/v1/auth/login'),
            headers: const <String, Object>{
              'origin': 'https://phonarr.example.com',
              'content-type': 'application/json',
            },
            body: jsonEncode(const <String, Object?>{
              'username': 'admin',
              'password': 'very strong password 123',
            }),
          ),
        );
        expect(loginNoProtoHeader.statusCode, 200);
        expect(loginNoProtoHeader.headers['set-cookie'], contains('Secure'));
      },
    );

    test('sets Secure cookie from HTTPS PUBLIC_BASE_URL even without trusted proxy and not for HTTP', () async {
      final httpsApp = PhonarrApp.create(
        config: buildConfig(publicBaseUrl: 'https://phonarr.example.com'),
        database: PhonarrDatabase.inMemory(),
        passwordHasher: _FakePasswordHasher(),
      );
      addTearDown(httpsApp.close);

      final setupHttps = await httpsApp.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8090/api/v1/auth/setup'),
          headers: const <String, String>{
            'origin': 'https://phonarr.example.com',
            'content-type': 'application/json',
          },
          body: jsonEncode(const <String, Object?>{
            'username': 'admin',
            'password': 'very strong password 123',
          }),
        ),
      );
      expect(setupHttps.statusCode, 201);
      expect(setupHttps.headers['set-cookie'], contains('Secure'));

      final httpApp = PhonarrApp.create(
        config: buildConfig(publicBaseUrl: 'http://phonarr.example.com'),
        database: PhonarrDatabase.inMemory(),
        passwordHasher: _FakePasswordHasher(),
      );
      addTearDown(httpApp.close);

      final setupHttp = await httpApp.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8090/api/v1/auth/setup'),
          headers: const <String, String>{
            'origin': 'http://phonarr.example.com',
            'content-type': 'application/json',
          },
          body: jsonEncode(const <String, Object?>{
            'username': 'admin',
            'password': 'very strong password 123',
          }),
        ),
      );
      expect(setupHttp.statusCode, 201);
      expect(setupHttp.headers['set-cookie'], isNot(contains('Secure')));
    });
  });

  group('API key, CSRF, and Content-Type enforcement', () {
    test('rejects query-string API key and invalid X-Api-Key without cookie fallback', () async {
      final app = PhonarrApp.create(
        config: buildConfig(),
        database: PhonarrDatabase.inMemory(),
        passwordHasher: _FakePasswordHasher(),
      );
      addTearDown(app.close);

      final setup = await app.handler(
        jsonRequest(
          'POST',
          '/api/v1/auth/setup',
          body: const <String, Object?>{
            'username': 'admin',
            'password': 'very strong password 123',
          },
        ),
      );
      final cookiePair = setup.headers['set-cookie']!.split(';').first;

      // Query string API key rejected.
      final queryKey = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'http://localhost:8090/api/v1/system/status?api_key=test-master-api-key-123456',
          ),
        ),
      );
      expect(queryKey.statusCode, 401);

      // Invalid X-Api-Key does not fall back to valid session cookie.
      final invalidHeaderWithCookie = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8090/api/v1/system/status'),
          headers: <String, String>{
            'x-api-key': 'wrong-key',
            'cookie': cookiePair,
          },
        ),
      );
      expect(invalidHeaderWithCookie.statusCode, 401);

      // Valid X-Api-Key succeeds and bypasses Origin CSRF.
      final validMachine = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8090/api/v1/requests'),
          headers: const <String, String>{
            'x-api-key': 'test-master-api-key-123456',
            'content-type': 'application/json',
          },
          body: jsonEncode(const <String, Object?>{
            'externalId': 'RJ123456',
            'title': 'Sample Work',
            'requestedBy': 'uniseerr',
          }),
        ),
      );
      expect(validMachine.statusCode, 202);
    });

    test(
      'blocks cross-site CSRF and non-JSON Content-Type with 403/415',
      () async {
        final app = PhonarrApp.create(
          config: buildConfig(),
          database: PhonarrDatabase.inMemory(),
          passwordHasher: _FakePasswordHasher(),
        );
        addTearDown(app.close);

        final crossSite = await app.handler(
          shelf.Request(
            'POST',
            Uri.parse('http://localhost:8090/api/v1/auth/login'),
            headers: const <String, String>{
              'origin': 'https://evil.example',
              'content-type': 'application/json',
            },
            body: '{}',
          ),
        );
        expect(crossSite.statusCode, 403);

        final missingOrigin = await app.handler(
          shelf.Request(
            'POST',
            Uri.parse('http://localhost:8090/api/v1/auth/login'),
            headers: const <String, String>{'content-type': 'application/json'},
            body: '{}',
          ),
        );
        expect(missingOrigin.statusCode, 403);

        final nonJson = await app.handler(
          shelf.Request(
            'POST',
            Uri.parse('http://localhost:8090/api/v1/auth/login'),
            headers: const <String, String>{
              'origin': 'http://localhost:8090',
              'content-type': 'text/plain',
            },
            body: 'hello',
          ),
        );
        expect(nonJson.statusCode, 415);

        // Even X-Api-Key requests must send application/json on POST.
        final machineNonJson = await app.handler(
          shelf.Request(
            'POST',
            Uri.parse('http://localhost:8090/api/v1/requests'),
            headers: const <String, String>{
              'x-api-key': 'test-master-api-key-123456',
              'content-type': 'text/plain',
            },
            body: '{}',
          ),
        );
        expect(machineNonJson.statusCode, 415);
      },
    );
  });
}
