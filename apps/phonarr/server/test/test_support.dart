import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:phonarr/phonarr.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Issues session cookie + matching Origin headers for authenticated UI/admin
/// route tests without invoking native `libargon2`.
Map<String, String> issueTestSessionHeaders(
  PhonarrDatabase database, {
  String origin = 'http://localhost:8090',
  String token = 'phonarr-test-session-token',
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
  return <String, String>{'cookie': 'phonarr_session=$token', 'origin': origin};
}

/// Creates an isolated temporary directory under this package's
/// `.dart_tool/test_tmp/` root instead of the OS temporary directory.
Future<Directory> createPackageTestTempDir(String prefix) async {
  final root = Directory(
    path.join(Directory.current.path, '.dart_tool', 'test_tmp'),
  );
  await root.create(recursive: true);
  return root.createTemp(prefix);
}
