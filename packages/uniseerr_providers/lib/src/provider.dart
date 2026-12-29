import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:meta/meta.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'provider_pool.dart';

/// Read-only built-in JavaScript metadata extensions (TMDB, AniList).
///
/// Content and store sources are user-installed extensions managed from
/// external repositories through the isolated runner sidecars.
final class ProviderExtension {
  ProviderExtension._(this.id, this._script, {this._pool});

  final String id;
  final String _script;
  final ProviderPool? _pool;

  ProviderExtension _withPool(ProviderPool pool) =>
      ProviderExtension._(id, _script, pool: pool);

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

  static Future<Directory?> _tryDirectory() async {
    if (_directoryOverride case final Directory override) return override;
    final configured = Platform.environment['PROVIDER_DIRECTORY'];
    if (configured != null && configured.trim().isNotEmpty) {
      return Directory(configured.trim());
    }
    final Uri? uri;
    try {
      uri = await Isolate.resolvePackageUri(
        Uri.parse('package:uniseerr_providers/providers/'),
      );
    } on UnsupportedError {
      return null;
    }
    return uri != null && uri.scheme == 'file' ? Directory.fromUri(uri) : null;
  }

  static Future<Directory> directory() async {
    final resolved = await _tryDirectory();
    if (resolved == null) {
      throw const NotFoundError('Provider directory unavailable.');
    }
    return resolved;
  }

  static final RegExp _providerIdPattern = RegExp(
    r'^[a-z0-9][a-z0-9_-]{0,63}$',
  );

  static Future<ProviderExtension> load(String id, {ProviderPool? pool}) async {
    if (!_providerIdPattern.hasMatch(id)) {
      throw const ValidationError('Invalid provider ID.');
    }
    final root = await directory();
    final file = File.fromUri(root.uri.resolve('$id.js'));
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw NotFoundError('Provider "$id" is not installed.');
    }
    return ProviderExtension._(id, await file.readAsString(), pool: pool);
  }

  static final _installedByDirectory =
      <String, Future<List<ProviderExtension>>>{};
  static final _manifestsByDirectory =
      <String, Future<Map<String, Map<String, Object?>>>>{};

  static Future<List<ProviderExtension>> installed({ProviderPool? pool}) async {
    final root = await _tryDirectory();
    if (root == null) return <ProviderExtension>[];
    final key = root.path;
    final cached = _installedByDirectory[key];
    if (cached != null) {
      final items = await cached;
      return pool == null
          ? List<ProviderExtension>.of(items)
          : items.map((entry) => entry._withPool(pool)).toList();
    }
    final future = () async {
      if (!await root.exists()) {
        return <ProviderExtension>[];
      }
      final result = <ProviderExtension>[];
      await for (final file in root.list(followLinks: false)) {
        final name = file.uri.pathSegments.last;
        if (file is File && name.endsWith('.js')) {
          final id = name.substring(0, name.length - 3);
          if (!_providerIdPattern.hasMatch(id)) {
            continue;
          }
          result.add(await load(id));
        }
      }
      return result;
    }();
    _installedByDirectory[key] = future;
    try {
      final items = await future;
      return pool == null
          ? List<ProviderExtension>.of(items)
          : items.map((entry) => entry._withPool(pool)).toList();
    } catch (_) {
      if (identical(_installedByDirectory[key], future)) {
        unawaited(_installedByDirectory.remove(key));
      }
      rethrow;
    }
  }

  static Future<Map<String, Map<String, Object?>>> manifests({
    ProviderPool? pool,
  }) async {
    final root = await _tryDirectory();
    if (root == null) return <String, Map<String, Object?>>{};
    if (pool != null) {
      final extensions = await installed(pool: pool)
        ..sort((a, b) => a.id.compareTo(b.id));
      final entries = await Future.wait(
        extensions.map(
          (extension) async =>
              MapEntry(extension.id, await extension.describe(pool: pool)),
        ),
      );
      return Map<String, Map<String, Object?>>.fromEntries(entries);
    }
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

  static Future<Set<String>> coverHosts({ProviderPool? pool}) async => {
    for (final item in (await manifests(pool: pool)).values)
      ...?(item['covers'] as List<Object?>?)?.cast<String>(),
  };

  static final _descriptors =
      <String, ({String script, Future<Map<String, Object?>> result})>{};

  Future<Map<String, Object?>> describe({ProviderPool? pool}) async {
    final effectivePool = pool ?? _pool;
    if (effectivePool != null) {
      return invoke('manifest', const <String, Object?>{}, pool: effectivePool);
    }
    final cached = _descriptors[id];
    if (cached != null && cached.script == _script) return cached.result;
    final result = invoke('manifest', const <String, Object?>{});
    final entry = (script: _script, result: result);
    _descriptors[id] = entry;
    try {
      return await result;
    } catch (_) {
      if (identical(_descriptors[id]?.result, result)) {
        _descriptors.remove(id);
      }
      rethrow;
    }
  }

  /// Closes the shared JavaScript provider isolate pool (useful in tests and
  /// graceful shutdown).
  static void closePool() => closeSharedProviderPool();

  /// Runs [operation] in a fresh realm isolated from other calls.
  Future<Map<String, Object?>> invoke(
    String operation,
    Map<String, Object?> input, {
    Future<Map<String, Object?>> Function(Map<String, Object?>)? request,
    ProviderPool? pool,
  }) => (pool ?? _pool ?? sharedProviderPool()).invoke(
    id,
    _script,
    operation,
    input,
    request: request,
  );
}
