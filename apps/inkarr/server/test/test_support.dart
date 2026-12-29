import 'dart:io';

import 'package:inkarr/inkarr.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Deterministic UTC timestamp used across Inkarr server tests.
final DateTime fixedTestUtcNow = DateTime.utc(2026, 12, 1, 12);

/// Issues session cookie + matching Origin headers for authenticated UI/admin
/// route tests without invoking native `libargon2`.
Map<String, String> issueTestSessionHeaders(
  InkarrDatabase database, {
  String origin = 'http://localhost:8092',
  String token = 'inkarr-test-session-token',
}) {
  if (database.auth.getAdminAccount() == null) {
    database.auth.createAdminAccount(
      username: 'admin',
      passwordHash: 'fake-hash',
    );
  }
  final tokenHash = sha256Hex(token);
  database.auth.deleteSession(tokenHash);
  database.auth.createSession(
    tokenHash: tokenHash,
    username: 'admin',
    expiresAt: DateTime.utc(2099, 1, 1),
  );
  return <String, String>{'cookie': 'inkarr_session=$token', 'origin': origin};
}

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
