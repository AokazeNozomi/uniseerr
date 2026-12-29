import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/uniseerr_core.dart';

/// Persisted metadata entry for a single opaque cover token.
final class CoverMetadata {
  const CoverMetadata({
    required this.token,
    required this.canonicalKey,
    required this.isAdult,
    this.remoteUrl,
    this.instanceId,
    this.contentType,
  });

  factory CoverMetadata.fromJson(Map<String, Object?> json) {
    return CoverMetadata(
      token: json['token'] as String,
      canonicalKey: json['canonicalKey'] as String,
      isAdult: json['isAdult'] == true,
      remoteUrl: json['remoteUrl'] as String?,
      instanceId: json['instanceId'] as String?,
      contentType: json['contentType'] as String?,
    );
  }

  final String token;
  final String canonicalKey;
  final bool isAdult;
  final String? remoteUrl;
  final String? instanceId;
  final String? contentType;

  CoverMetadata withRatchetedAdult(bool nextIsAdult, {String? contentType}) {
    return CoverMetadata(
      token: token,
      canonicalKey: canonicalKey,
      isAdult: isAdult || nextIsAdult,
      remoteUrl: remoteUrl,
      instanceId: instanceId,
      contentType: contentType ?? this.contentType,
    );
  }

  bool sameContentAs(CoverMetadata other) =>
      token == other.token &&
      canonicalKey == other.canonicalKey &&
      isAdult == other.isAdult &&
      remoteUrl == other.remoteUrl &&
      instanceId == other.instanceId &&
      contentType == other.contentType;

  Map<String, Object?> toJson() => <String, Object?>{
    'token': token,
    'canonicalKey': canonicalKey,
    'isAdult': isAdult,
    if (remoteUrl != null) 'remoteUrl': remoteUrl,
    if (instanceId != null) 'instanceId': instanceId,
    if (contentType != null) 'contentType': contentType,
  };
}

/// Manages the bounded LRU cover token index, dirty tracking, and serialized
/// async/sync atomic persistence for `CoverStore`.
final class CoverIndexStore {
  CoverIndexStore({
    required this.cacheDirectory,
    required this.maxTokens,
    required this.indexSaveDebounce,
    required this.redactor,
    required this.logger,
    required this.onEvictToken,
    this.beforeRenameIndexFile,
  }) {
    _loadIndexSync();
  }

  static final Random _random = Random.secure();

  final Directory cacheDirectory;
  final int maxTokens;
  final Duration indexSaveDebounce;
  final SecretRedactor redactor;
  final Logger logger;
  final void Function(String token) onEvictToken;
  final FutureOr<void> Function(File tempFile)? beforeRenameIndexFile;

  final Map<String, CoverMetadata> _byToken = <String, CoverMetadata>{};
  final Map<String, String> _tokenByCanonicalKey = <String, String>{};
  final Map<String, Set<String>> _tokensByCanonicalKey =
      <String, Set<String>>{};
  Timer? _saveTimer;
  Future<void>? _activeSave;
  bool _indexDirty = false;
  bool _isClosed = false;

  File get _indexFile => File(path.join(cacheDirectory.path, 'index.json'));

  /// Active async index save future, if one is currently in flight.
  Future<void>? get pendingIndexSave => _activeSave;

  CoverMetadata? operator [](String token) => _byToken[token];

  String? tokenForCanonicalKey(String canonicalKey) =>
      _tokenByCanonicalKey[canonicalKey];

  Set<String>? tokensForCanonicalKey(String canonicalKey) =>
      _tokensByCanonicalKey[canonicalKey];

  /// Replaces a token's metadata in place without changing LRU order.
  void replaceInPlace(CoverMetadata metadata) {
    _byToken[metadata.token] = metadata;
    _tokenByCanonicalKey[metadata.canonicalKey] = metadata.token;
  }

  /// Moves [token] to the most-recently-used position in the LRU map.
  void touch(String token, CoverMetadata metadata) {
    _byToken.remove(token);
    _byToken[token] = metadata;
  }

  /// Inserts or updates [metadata] with monotonic adult ratcheting and LRU
  /// eviction, returning whether the persisted index content changed.
  bool put(CoverMetadata metadata) {
    final existing = _byToken[metadata.token];
    final merged = existing != null
        ? metadata.withRatchetedAdult(existing.isAdult)
        : metadata;
    final changed = existing == null || !existing.sameContentAs(merged);
    _byToken.remove(merged.token);
    _byToken[merged.token] = merged;
    _tokensByCanonicalKey
        .putIfAbsent(merged.canonicalKey, () => <String>{})
        .add(merged.token);
    final previousForCanonical = _tokenByCanonicalKey[merged.canonicalKey];
    if (previousForCanonical == null ||
        _byToken[previousForCanonical]?.isAdult != true ||
        merged.isAdult) {
      _tokenByCanonicalKey[merged.canonicalKey] = merged.token;
    }
    while (_byToken.length > maxTokens) {
      final oldestToken = _byToken.keys.first;
      final evicted = _byToken.remove(oldestToken);
      if (evicted != null) {
        final keyTokens = _tokensByCanonicalKey[evicted.canonicalKey];
        if (keyTokens != null) {
          keyTokens.remove(oldestToken);
          if (keyTokens.isEmpty) {
            _tokensByCanonicalKey.remove(evicted.canonicalKey);
          }
        }
        if (_tokenByCanonicalKey[evicted.canonicalKey] == oldestToken) {
          if (keyTokens != null && keyTokens.isNotEmpty) {
            _tokenByCanonicalKey[evicted.canonicalKey] = keyTokens.first;
          } else {
            _tokenByCanonicalKey.remove(evicted.canonicalKey);
          }
        }
        onEvictToken(oldestToken);
      }
    }
    return changed;
  }

  /// Permanently marks every token belonging to [canonicalKey] as adult
  /// without disturbing LRU order.
  bool ratchetCanonicalKeyAdult(String canonicalKey) {
    final tokens = _tokensByCanonicalKey[canonicalKey];
    if (tokens == null || tokens.isEmpty) {
      return false;
    }
    var changed = false;
    for (final token in tokens) {
      final metadata = _byToken[token];
      if (metadata == null || metadata.isAdult) {
        continue;
      }
      _byToken[token] = metadata.withRatchetedAdult(true);
      changed = true;
    }
    if (changed) {
      scheduleSave();
    }
    return changed;
  }

  /// Permanently marks every token belonging to [instanceId] as adult without
  /// disturbing LRU order.
  bool ratchetInstanceAdult(String instanceId) {
    if (instanceId.isEmpty) {
      return false;
    }
    var changed = false;
    for (final entry in _byToken.entries.toList(growable: false)) {
      final metadata = entry.value;
      if (metadata.instanceId != instanceId || metadata.isAdult) {
        continue;
      }
      _byToken[entry.key] = metadata.withRatchetedAdult(true);
      changed = true;
    }
    if (changed) {
      scheduleSave();
    }
    return changed;
  }

  /// Marks the index dirty and schedules a debounced asynchronous flush.
  void scheduleSave() {
    _indexDirty = true;
    if (_isClosed || _saveTimer != null) {
      return;
    }
    _saveTimer = Timer(indexSaveDebounce, () {
      _saveTimer = null;
      unawaited(_flushAsync());
    });
  }

  /// Stops scheduling further saves and synchronously flushes any pending
  /// dirty state only when no async save is actively in flight (preventing
  /// concurrent rename races with the active save).
  void close() {
    _isClosed = true;
    _saveTimer?.cancel();
    _saveTimer = null;
    if (_activeSave == null) {
      _flushDirtySyncSafely();
    }
  }

  void _flushDirtySyncSafely() {
    if (!_indexDirty) {
      return;
    }
    try {
      _saveIndexSync();
      _indexDirty = false;
    } on Object catch (error) {
      logger.warning(
        'Failed to flush cover cache index during shutdown: '
        '${redactor.redactString(error.toString())}',
      );
    }
  }

  Future<void> _flushAsync() async {
    if (_isClosed || !_indexDirty) {
      return;
    }
    if (_activeSave != null) {
      scheduleSave();
      return;
    }
    _indexDirty = false;
    final encoded = _encodeIndexJson();
    final completer = Completer<void>();
    _activeSave = completer.future;
    try {
      final wrote = await _writeIndexFileAsync(encoded);
      if (!wrote) {
        _indexDirty = true;
      }
    } on Object {
      _indexDirty = true;
    } finally {
      if (identical(_activeSave, completer.future)) {
        _activeSave = null;
      }
      if (_isClosed) {
        _flushDirtySyncSafely();
      } else if (_indexDirty) {
        scheduleSave();
      }
      completer.complete();
    }
  }

  Future<bool> _writeIndexFileAsync(String encoded) async {
    if (_isClosed) {
      return false;
    }
    final hook = beforeRenameIndexFile;
    if (hook == null) {
      await atomicWriteFile(_indexFile, utf8.encode(encoded));
      return true;
    }
    if (!await cacheDirectory.exists()) {
      if (_isClosed) {
        return false;
      }
      await cacheDirectory.create(recursive: true);
    }
    final temp = File('${_indexFile.path}.${randomHex()}.tmp');
    try {
      if (_isClosed) {
        return false;
      }
      await temp.writeAsString(encoded, flush: true);
      await hook(temp);
      if (_isClosed) {
        if (await temp.exists()) {
          await temp.delete();
        }
        return false;
      }
      await temp.rename(_indexFile.path);
      return true;
    } on Object {
      if (await temp.exists()) {
        await temp.delete();
      }
      rethrow;
    }
  }

  void _loadIndexSync() {
    if (!_indexFile.existsSync()) {
      return;
    }
    try {
      final decoded = jsonDecode(_indexFile.readAsStringSync());
      if (decoded is! Map) {
        return;
      }
      for (final entry in decoded.entries) {
        if (entry.key is! String || entry.value is! Map) {
          continue;
        }
        final metadata = CoverMetadata.fromJson(
          Map<String, Object?>.from(entry.value as Map),
        );
        final existing = _byToken[metadata.token];
        final merged = existing != null
            ? existing.withRatchetedAdult(
                metadata.isAdult,
                contentType: metadata.contentType,
              )
            : metadata;
        put(merged);
      }
    } on Object catch (error) {
      logger.warning(
        'Ignoring unreadable cover cache index; rebuilding on demand: '
        '${redactor.redactString(error.toString())}',
      );
    }
  }

  String _encodeIndexJson() => jsonEncode(<String, Object?>{
    for (final entry in _byToken.entries) entry.key: entry.value.toJson(),
  });

  void _saveIndexSync() {
    if (!cacheDirectory.existsSync()) {
      cacheDirectory.createSync(recursive: true);
    }
    final temp = File('${_indexFile.path}.${randomHex()}.tmp');
    try {
      temp.writeAsStringSync(_encodeIndexJson(), flush: true);
      temp.renameSync(_indexFile.path);
    } on Object {
      if (temp.existsSync()) {
        temp.deleteSync();
      }
      rethrow;
    }
  }

  static String randomHex([int byteCount = 8]) {
    return List<String>.generate(
      byteCount,
      (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }
}
