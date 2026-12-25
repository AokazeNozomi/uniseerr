import 'dart:io';

import 'package:test/test.dart';

import '../bin/copy_providers.dart' as pack;

void main() {
  for (final app in ['uniseerr', 'inkarr', 'phonarr']) {
    test(
      'bundled $app package enforces per-app account and file capabilities',
      () async {
        final directory = await Directory.systemTemp.createTemp();
        addTearDown(() => directory.delete(recursive: true));
        await pack.copyProviders(directory, app);
        expect(
          File.fromUri(directory.uri.resolve('native_http.py')).existsSync(),
          isFalse,
        );
        expect(
          File.fromUri(directory.uri.resolve('downloads/transfer.py'))
              .existsSync(),
          isFalse,
        );
        final result = await Process.run(
          Platform.resolvedExecutable,
          ['run', 'test/fixtures/check_bundle.dart'],
          environment: {'PROVIDER_DIRECTORY': directory.path, 'TEST_APP': app},
        );
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }
}
