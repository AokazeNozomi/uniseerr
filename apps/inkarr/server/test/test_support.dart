import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:test/test.dart';

/// Deterministic UTC timestamp used across Inkarr server tests.
final DateTime fixedTestUtcNow = DateTime.utc(2026, 12, 1, 12);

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
