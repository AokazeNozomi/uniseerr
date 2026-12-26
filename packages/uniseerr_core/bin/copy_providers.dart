import 'dart:convert';
import 'dart:io';

import 'package:uniseerr_core/uniseerr_core.dart';

/// Packages distribution providers and helper runtimes for [app] into [output].
Future<void> copyProviders(Directory output, String app) async {
  if (!const {'uniseerr', 'inkarr', 'phonarr'}.contains(app)) {
    throw ArgumentError('Expected application uniseerr, inkarr, or phonarr.');
  }
  await output.create(recursive: true);
  if (!await output.list().isEmpty) {
    throw ArgumentError('Provider output must be empty.');
  }
  final root = await ProviderExtension.directory();
  var copiedPythonProvider = false;
  for (final extension in await ProviderExtension.installed()) {
    final manifest = await extension.invoke('manifest', {});
    if (!(manifest['apps']! as List<Object?>).contains(app)) continue;
    final name = '${extension.id}.${extension.isPython ? "py" : "js"}';
    await File.fromUri(root.uri.resolve(name))
        .copy(output.uri.resolve(name).toFilePath());
    if (extension.isPython) {
      copiedPythonProvider = true;
      final account = app == 'uniseerr'
          ? manifest['portalAccount'] as Map<String, Object?>?
          : manifest['receiverAccount'] as Map<String, Object?>?;
      final descriptor =
          {
              ...manifest,
              ...?account,
              'capabilities': [
                for (final operation in manifest['capabilities']! as List)
                  if (app != 'uniseerr' || operation != 'download') operation,
                if (account?['localSession'] == true) 'login',
                if (account?['sessionProtocol'] == 'verified-v1')
                  'verifySession',
                if (account != null) 'purchases',
                if (app != 'uniseerr' &&
                    account?['downloadProtocol'] == 'originals-v1')
                  'download',
              ],
            }
            ..remove('portalAccount')
            ..remove('receiverAccount');
      if (app != 'uniseerr' && account?['downloadProtocol'] == 'originals-v1') {
        descriptor['downloadMedia'] = app == 'inkarr' ? 'manga' : 'audio';
      }
      if (account != null) descriptor.remove('accountUnavailable');
      await File.fromUri(output.uri.resolve('${extension.id}.provider.json'))
          .writeAsString(jsonEncode(descriptor));
    }
    final download = File.fromUri(root.uri.resolve('downloads/$name'));
    if (app != 'uniseerr' && await download.exists()) {
      final directory = await Directory.fromUri(
        output.uri.resolve('downloads/'),
      ).create();
      await download.copy(directory.uri.resolve(name).toFilePath());
    }
  }
  if (copiedPythonProvider) {
    for (final file in const <String>['worker.py', 'provider_errors.py']) {
      await File.fromUri(root.uri.resolve(file))
          .copy(output.uri.resolve(file).toFilePath());
    }
  }
}

Future<void> main(List<String> args) async {
  if (args.length != 2) {
    throw ArgumentError('Expected an empty output directory and app name.');
  }
  await copyProviders(Directory(args[0]), args[1]);
}
