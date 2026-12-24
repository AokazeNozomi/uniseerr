import 'dart:io';

import 'package:uniseerr_foundation/uniseerr_foundation.dart';

Future<void> main(List<String> args) async {
  if (args.length != 2 ||
      !const {'uniseerr', 'inkarr', 'phonarr'}.contains(args.last)) {
    throw ArgumentError(
      'Expected a new output directory and application name.',
    );
  }
  final output = await Directory(args.first).create(recursive: true);
  if (!await output.list().isEmpty) {
    throw ArgumentError('Provider output must be empty.');
  }
  final root = await ProviderExtension.directory();
  final app = args[1];
  for (final extension in await ProviderExtension.installed()) {
    final manifest = await extension.invoke('manifest', {});
    if (!(manifest['apps']! as List<Object?>).contains(app)) continue;
    final name = '${extension.id}.js';
    await File.fromUri(root.uri.resolve(name))
        .copy(output.uri.resolve(name).toFilePath());
    if (manifest['python'] == true) {
      for (final file in ['worker.py', '${extension.id}.py']) {
        await File.fromUri(root.uri.resolve(file))
            .copy(output.uri.resolve(file).toFilePath());
      }
    }
    final download = File.fromUri(root.uri.resolve('downloads/$name'));
    if (app != 'uniseerr' && await download.exists()) {
      final directory = await Directory.fromUri(
        output.uri.resolve('downloads/'),
      ).create();
      await download.copy(directory.uri.resolve(name).toFilePath());
    }
  }
}
