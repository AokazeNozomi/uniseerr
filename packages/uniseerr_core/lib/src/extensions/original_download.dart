import 'dart:io';

import '../errors/domain_errors.dart';
import 'cookies.dart';
import 'provider.dart';
import 'python_host.dart';

/// A single private invocation owns discovery, permits and staged files.
/// Worker callbacks contain sanitized origins or an ordered list of basenames.
final class OriginalDownload {
  OriginalDownload(this.root, this.check, this.selectPaths);
  final Directory root;
  final void Function() check;
  final Iterable<String> Function(Iterable<String>)? selectPaths;
  static const _invalid = UpstreamError('Invalid provider archive set.');
  static final _namePattern = RegExp(r'^[A-Za-z0-9_-]{1,80}\.(zip|rar|7z)$');

  Future<AdapterMessage> run(
    String id,
    AdapterMessage input,
    List<ProviderCookie> cookies,
    Future<AdapterMessage> Function(AdapterMessage) permit,
    int limit,
  ) async {
    final type = await FileSystemEntity.type(root.path, followLinks: false);
    if (type != FileSystemEntityType.directory) throw _invalid;
    final staging = await root.createTemp('original-');
    final files = <String, File>{};
    final reserved = <String>{};
    try {
      final result = await PythonHost.invoke(
        await ProviderExtension.directory(),
        id,
        {
          'operation': 'download',
          'input': {'externalId': input['externalId']},
        },
        (message) async {
          check();
          if (message['names'] case final List<Object?> names) {
            if (names.isEmpty ||
                reserved.length + names.length > 100 ||
                names.any((name) => name is! String)) {
              throw _invalid;
            }
            final paths = names.cast<String>();
            final batchSeen = <String>{};
            for (final name in paths) {
              final lower = name.toLowerCase();
              if (!_namePattern.hasMatch(name) ||
                  reserved.contains(lower) ||
                  !batchSeen.add(lower)) {
                throw _invalid;
              }
            }
            reserved.addAll(batchSeen);
            final selected = selectPaths?.call(paths).toSet() ?? paths.toSet();
            final batchSelected = <String>[];
            for (final name in paths.where(selected.contains)) {
              files[name] = File.fromUri(staging.uri.resolve(name));
              batchSelected.add(name);
            }
            return {'selected': batchSelected};
          }
          final uri = Uri.tryParse(message['url'] as String? ?? '');
          if (uri == null ||
              uri.path != '/' ||
              uri.hasQuery ||
              uri.hasFragment) {
            throw _invalid;
          }
          return permit(message);
        },
        privateInput: {
          'cookies': cookies.map((c) => c.toJson()).toList(),
          'directory': staging.absolute.path,
          'limit': limit,
        },
      );
      check();
      final sizes = result['sizes'];
      final entries = await staging.list(followLinks: false).toList();
      if (sizes is! AdapterMessage ||
          sizes.length != files.length ||
          files.isEmpty ||
          entries.length != files.length) {
        throw _invalid;
      }
      var remaining = limit;
      for (final entry in files.entries) {
        final file = entry.value;
        if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file) {
          throw _invalid;
        }
        final size = await file.length();
        if (size <= 0 || sizes[entry.key] != size || (remaining -= size) < 0) {
          throw _invalid;
        }
      }
      return {'paths': files.values.map((file) => file.path).toList()};
    } catch (_) {
      if (await staging.exists()) await staging.delete(recursive: true);
      rethrow;
    }
  }
}
