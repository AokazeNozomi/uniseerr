import 'dart:io';

import 'package:path/path.dart' as path;

/// Creates an isolated temporary directory under this package's
/// `.dart_tool/test_tmp/` root instead of the OS temporary directory.
Future<Directory> createPackageTestTempDir(String prefix) async {
  final root = Directory(
    path.join(Directory.current.path, '.dart_tool', 'test_tmp'),
  );
  await root.create(recursive: true);
  return root.createTemp(prefix);
}
