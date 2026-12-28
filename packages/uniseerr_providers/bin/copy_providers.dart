import 'dart:io';

import 'package:uniseerr_providers/uniseerr_providers.dart';

/// Packages built-in JavaScript metadata extensions for [app] into [output].
Future<void> copyProviders(Directory output, String app) async {
  if (!const {'uniseerr', 'inkarr', 'phonarr'}.contains(app)) {
    throw ArgumentError('Expected application uniseerr, inkarr, or phonarr.');
  }
  await output.create(recursive: true);
  if (!await output.list().isEmpty) {
    throw ArgumentError('Provider output must be empty.');
  }
  final root = await ProviderExtension.directory();
  for (final extension in await ProviderExtension.installed()) {
    final manifest = await extension.invoke('manifest', {});
    if (!(manifest['apps']! as List<Object?>).contains(app)) continue;
    final name = '${extension.id}.js';
    await File.fromUri(root.uri.resolve(name))
        .copy(output.uri.resolve(name).toFilePath());
  }
}

Future<void> main(List<String> args) async {
  if (args.length != 2) {
    throw ArgumentError('Expected an empty output directory and app name.');
  }
  await copyProviders(Directory(args[0]), args[1]);
}
