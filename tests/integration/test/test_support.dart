import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as path;
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Deterministic UTC timestamp used across cross-app loopback integration tests.
final DateTime integrationFixedNow = DateTime.utc(2026, 12, 27, 18, 0);

/// Minimal valid JPEG bytes passing raster magic-header verification.
final Uint8List minimalJpegBytes = Uint8List.fromList(const <int>[
  0xFF,
  0xD8,
  0xFF,
  0xE0,
  0x00,
  0x10,
  0x4A,
  0x46,
  0x49,
  0x46,
  0x00,
  0x01,
  0x01,
  0x00,
  0x00,
  0x01,
  0x00,
  0x01,
  0x00,
  0x00,
  0xFF,
  0xD9,
]);

/// Creates an isolated temporary directory under `.dart_tool/test_tmp/` and
/// registers automatic cleanup via [addTearDown].
Directory createIntegrationTempDir(String prefix) {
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

/// Starts a real HTTP loopback server for [handler] on an ephemeral port and
/// registers teardown cleanup.
Future<({HttpServer server, String baseUrl})> startLoopbackServer(
  shelf.Handler handler,
) async {
  final server = await shelf_io.serve(handler, InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  return (server: server, baseUrl: 'http://127.0.0.1:${server.port}');
}

/// Fast deterministic [PasswordHasher] avoiding Argon2 cost in integration tests.
final class FastTestPasswordHasher implements PasswordHasher {
  const FastTestPasswordHasher();

  @override
  Future<String> hash(String password) async => 'fast\$${sha256Hex(password)}';

  @override
  Future<bool> verify(String password, String encodedHash) async =>
      encodedHash == 'fast\$${sha256Hex(password)}';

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
