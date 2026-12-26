import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:meta/meta.dart';

import '../errors/domain_errors.dart';
import 'provider_pool.dart';
import 'python_host.dart';

/// Read-only distribution scripts. Community artifacts stay in runners.
final class ProviderExtension {
  ProviderExtension._(this.id, this._script, {this.pythonManifest});
  final Map<String, Object?>? pythonManifest;
  bool get isPython => pythonManifest != null;
  final String id;
  final String _script;

  static Directory? _directoryOverride;

  /// Overrides the extension directory for tests and clears cached manifests.
  @visibleForTesting
  static void setDirectoryOverride(Directory? directory) {
    _directoryOverride = directory;
    clearCache();
  }

  /// Clears cached extension listings and manifests.
  @visibleForTesting
  static void clearCache() {
    _installedByDirectory.clear();
    _manifestsByDirectory.clear();
    _descriptors.clear();
  }

  static Future<Directory> directory() async {
    if (_directoryOverride case final Directory override) return override;
    final configured = Platform.environment['PROVIDER_DIRECTORY'];
    if (configured != null && configured.trim().isNotEmpty) {
      return Directory(configured.trim());
    }
    final uri = await Isolate.resolvePackageUri(
      Uri.parse('package:uniseerr_core/providers/'),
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
    final manifest = File.fromUri(root.uri.resolve('$id.provider.json'));
    if (await FileSystemEntity.type(manifest.path, followLinks: false) ==
        FileSystemEntityType.file) {
      final data =
          jsonDecode(await manifest.readAsString()) as Map<String, Object?>;
      if (const {'worker', 'provider_errors'}.contains(id) ||
          data['runtime'] != 'python' ||
          data['capabilities'] is! List ||
          data['apps'] is! List ||
          await File.fromUri(root.uri.resolve('$id.js')).exists()) {
        throw const ValidationError(
          'Invalid or duplicate provider registration.',
        );
      }
      final module = root.uri
          .resolve(download ? 'downloads/$id.py' : '$id.py')
          .toFilePath();
      if (await FileSystemEntity.type(module, followLinks: false) !=
          FileSystemEntityType.file) {
        throw NotFoundError('Provider "$id" implementation is missing.');
      }
      return ProviderExtension._(id, '', pythonManifest: data);
    }
    final file = File.fromUri(
      root.uri.resolve(download ? 'downloads/$id.js' : '$id.js'),
    );
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw NotFoundError('Provider "$id" is not installed.');
    }
    return ProviderExtension._(id, await file.readAsString());
  }

  static final _installedByDirectory =
      <String, Future<List<ProviderExtension>>>{};
  static final _manifestsByDirectory =
      <String, Future<Map<String, Map<String, Object?>>>>{};

  static Future<List<ProviderExtension>> installed() async {
    final root = await directory();
    final key = root.path;
    final cached = _installedByDirectory[key];
    if (cached != null) return List<ProviderExtension>.of(await cached);
    final future = () async {
      final result = <ProviderExtension>[];
      await for (final file in root.list(followLinks: false)) {
        final name = file.uri.pathSegments.last;
        if (file is File && name.endsWith('.provider.json')) {
          result.add(
            await load(
              name.substring(0, name.length - '.provider.json'.length),
            ),
          );
        } else if (file is File && name.endsWith('.js')) {
          result.add(await load(name.substring(0, name.length - 3)));
        }
      }
      return result;
    }();
    _installedByDirectory[key] = future;
    try {
      return List<ProviderExtension>.of(await future);
    } catch (_) {
      if (identical(_installedByDirectory[key], future)) {
        unawaited(_installedByDirectory.remove(key));
      }
      rethrow;
    }
  }

  static Future<Map<String, Map<String, Object?>>> manifests() async {
    final root = await directory();
    final key = root.path;
    final cached = _manifestsByDirectory[key];
    if (cached != null) {
      return Map<String, Map<String, Object?>>.of(await cached);
    }
    final future = () async {
      final extensions = await installed()
        ..sort((a, b) => a.id.compareTo(b.id));
      final entries = await Future.wait(
        extensions.map(
          (extension) async =>
              MapEntry(extension.id, await extension.describe()),
        ),
      );
      return Map<String, Map<String, Object?>>.fromEntries(entries);
    }();
    _manifestsByDirectory[key] = future;
    try {
      return Map<String, Map<String, Object?>>.of(await future);
    } catch (_) {
      if (identical(_manifestsByDirectory[key], future)) {
        unawaited(_manifestsByDirectory.remove(key));
      }
      rethrow;
    }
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
    if (isPython) return pythonManifest!;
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

  static final _pool = ProviderPool();

  /// Closes the shared JavaScript provider isolate pool (useful in tests and
  /// graceful shutdown).
  static void closePool() => _pool.close();

  /// A new realm isolates each call, including overlapping requests to the same store.
  Future<Map<String, Object?>> invoke(
    String operation,
    Map<String, Object?> input, {
    Future<Map<String, Object?>> Function(Map<String, Object?>)? request,
  }) async {
    if (!isPython) {
      return _pool.invoke(id, _script, operation, input, request: request);
    }
    if (operation == 'manifest') return pythonManifest!;
    if (!(pythonManifest!['capabilities']! as List).contains(operation)) {
      throw const ForbiddenError('Unsupported Python provider operation.');
    }
    return PythonHost.invoke(
      await directory(),
      id,
      {'operation': operation, 'input': input},
      request ??
          (_) => throw const ForbiddenError('Provider capability unavailable.'),
    );
  }
}
