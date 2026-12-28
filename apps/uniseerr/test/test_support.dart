import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as path;
import 'package:pointycastle/export.dart';
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Creates an isolated temporary directory under `.dart_tool/test_tmp/` and
/// registers automatic cleanup via [addTearDown].
Directory createPackageTestTempDir(String prefix) {
  final root = Directory(
    path.join(Directory.current.path, '.dart_tool', 'test_tmp'),
  );
  root.createSync(recursive: true);
  final tempDirectory = root.createTempSync(prefix);
  addTearDown(() {
    if (tempDirectory.existsSync()) {
      tempDirectory.deleteSync(recursive: true);
    }
  });
  return tempDirectory;
}

final class FakePasswordHasher implements PasswordHasher {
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

final class SignedOidcFixture {
  SignedOidcFixture({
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

final Uint8List validPngBytes = Uint8List.fromList(const <int>[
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

String extractCookieValue(String setCookieHeader, String name) {
  final firstSegment = setCookieHeader.split(';').first.trim();
  final parts = firstSegment.split('=');
  if (parts.length == 2 && parts.first == name) {
    return parts[1];
  }
  throw StateError('Cookie $name not found in "$setCookieHeader"');
}

const ({String key}) testStore = (key: 'retail');
const String testCoverHost = 'image.tmdb.org';
