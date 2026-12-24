import 'dart:convert';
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
    final name = '${extension.id}.${extension.isPython ? "py" : "js"}';
    await File.fromUri(root.uri.resolve(name))
        .copy(output.uri.resolve(name).toFilePath());
    if (extension.isPython) {
      final descriptor = {
        ...manifest,
        'capabilities': [
          for (final operation in manifest['capabilities']! as List)
            if (app != 'uniseerr' || operation != 'download') operation,
        ],
      };
      await File.fromUri(output.uri.resolve('${extension.id}.provider.json'))
          .writeAsString(jsonEncode(descriptor));
      for (final file in ['worker.py', 'native_http.py']) {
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
      if (extension.isPython) {
        await File.fromUri(root.uri.resolve('downloads/transfer.py'))
            .copy(directory.uri.resolve('transfer.py').toFilePath());
      }
    }
  }
}
