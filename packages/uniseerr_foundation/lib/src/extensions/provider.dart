import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import '../errors/domain_errors.dart';

/// Read-only distribution scripts. Community artifacts stay in runners.
final class ProviderExtension {
  ProviderExtension._(this.id, this._script);
  final String id;
  final String _script;

  static Future<Directory> directory() async {
    final configured = Platform.environment['PROVIDER_DIRECTORY'];
    if (configured != null) return Directory(configured);
    final uri = await Isolate.resolvePackageUri(
      Uri.parse('package:uniseerr_foundation/providers/'),
    );
    if (uri == null) {
      throw const NotFoundError('Provider directory unavailable.');
    }
    return Directory.fromUri(uri);
  }

  static Future<ProviderExtension> load(
    String id, {
    bool download = false,
  }) async {
    if (!RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$').hasMatch(id)) {
      throw const ValidationError('Invalid provider ID.');
    }
    final root = await directory();
    final file = File.fromUri(
      root.uri.resolve(download ? 'downloads/$id.js' : '$id.js'),
    );
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw NotFoundError('Provider "$id" is not installed.');
    }
    return ProviderExtension._(id, await file.readAsString());
  }

  static Future<List<ProviderExtension>> installed() async {
    final result = <ProviderExtension>[];
    await for (final file in (await directory()).list(followLinks: false)) {
      final name = file.uri.pathSegments.last;
      if (file is File && name.endsWith('.js')) {
        result.add(await load(name.substring(0, name.length - 3)));
      }
    }
    return result;
  }

  static Future<Map<String, Map<String, Object?>>> manifests() async {
    final entries = <String, Map<String, Object?>>{};
    for (final extension in await installed()) {
      entries[extension.id] = await extension.describe();
    }
    return entries;
  }

  static Future<Map<String, Map<String, Object?>>> stores() async {
    final entries = await manifests();
    entries.removeWhere((_, data) => data['cookieDomain'] is! String);
    return entries;
  }

  static Future<({String providerId, String externalId})?> identify(
    String name,
  ) async {
    for (final entry in (await stores()).entries) {
      if (!(entry.value['capabilities'] as List).contains('identify')) continue;
      final id = entry.key;
      final data = await (await load(id)).invoke('identify', {'name': name});
      if (data['externalId'] case final String externalId) {
        return (providerId: id, externalId: externalId);
      }
    }
    return null;
  }

  static Future<String?> defaultStore() async {
    final stores = await ProviderExtension.stores();
    return stores.length == 1 ? stores.keys.single : null;
  }

  static Future<Set<String>> coverHosts() async => {
    for (final item in (await manifests()).values)
      ...?(item['covers'] as List<Object?>?)?.cast<String>(),
  };

  static final _descriptors =
      <String, ({String script, Future<Map<String, Object?>> result})>{};

  Future<Map<String, Object?>> describe() async {
    final cached = _descriptors[id];
    if (cached != null && cached.script == _script) return cached.result;
    final result = invoke('manifest', {});
    _descriptors[id] = (script: _script, result: result);
    try {
      return await result;
    } catch (_) {
      _descriptors.remove(id);
      rethrow;
    }
  }

  static Future<String> _runner() async {
    final config = await Isolate.packageConfig;
    final base =
        config?.resolve('provider_runner/bundle/') ??
        File(Platform.resolvedExecutable).uri.resolve('../provider_runner/');
    final executable = File.fromUri(
      base.resolve(Platform.isWindows ? 'bin/runner.exe' : 'bin/runner'),
    );
    if (!await executable.exists()) {
      throw const UpstreamError(
        'Provider runner is missing. Run dart run uniseerr_provider_runner:build_provider_runner before starting the app.',
      );
    }
    return executable.path;
  }

  /// A fresh realm yields requests to a caller-supplied capability.
  Future<Map<String, Object?>> invoke(
    String operation,
    Map<String, Object?> input, {
    Future<Map<String, Object?>> Function(Map<String, Object?>)? request,
  }) async {
    final executable = await _runner();
    final worker = await Process.start(
      executable,
      const [],
      includeParentEnvironment: false,
      environment: {
        if (Platform.environment['SystemRoot'] case final String root)
          'SystemRoot': root,
      },
    );
    unawaited(worker.stderr.drain<void>());
    final lines = StreamIterator(
      worker.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
    final failure = UpstreamError('Provider "$id" failed during $operation.');
    try {
      Object? message = {
        'source': _script,
        'operation': operation,
        'input': input,
      };
      for (var i = 0; i <= 512; i++) {
        worker.stdin.writeln(jsonEncode(message));
        if (!await lines.moveNext().timeout(const Duration(seconds: 10))) {
          throw failure;
        }
        final step = jsonDecode(lines.current) as Map<String, Object?>;
        final value = step['value'];
        if (value is! Map<String, Object?>) throw failure;
        if (step['done'] == true) return value;
        if (request == null) {
          throw const ForbiddenError('Provider capability unavailable.');
        }
        message = await request(value);
      }
      throw const UpstreamError('Provider request limit reached.');
    } on TimeoutException {
      throw failure;
    } finally {
      worker.kill();
      await lines.cancel();
      try {
        await worker.stdin.close();
      } on IOException {
        /* worker already exited */
      }
      await worker.exitCode;
    }
  }
}
