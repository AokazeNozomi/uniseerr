import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:uniseerr_providers/uniseerr_providers.dart';

import '../storage/metadata_extension_repository.dart';
import '../storage/uniseerr_database.dart';
import 'portal_serializers.dart';

/// Manages HTTPS metadata extension repository CRUD, bounded index fetching,
/// manifest entry validation, and atomic single-transaction index replacement.
final class MetadataRepoSyncService {
  MetadataRepoSyncService({
    required this.database,
    required this.publicHttpClient,
    required this.ensureSeeded,
    required this.safeErrorSummary,
    required this.clock,
    required this.httpsOnly,
    required this.maxRepoResponseBytes,
    required this.maxRepoEntries,
  });

  static final RegExp _sha256HexPattern = RegExp(r'^[0-9a-f]{64}$');
  static final RegExp _controlCharStripPattern = RegExp(r'[\x00-\x1F\x7F]');
  static const Set<String> _genericRepoSegments = <String>{
    'index',
    'manifest',
    'repo',
    'repository',
    'catalog',
    'extensions',
    'extension',
    'metadata',
    'api',
    'raw',
    'main',
    'master',
    'v1',
    'v2',
    'v3',
  };

  final UniseerrDatabase database;
  final http.Client publicHttpClient;
  final Future<void> Function() ensureSeeded;
  final String Function(String raw) safeErrorSummary;
  final DateTime Function() clock;
  final bool httpsOnly;
  final int maxRepoResponseBytes;
  final int maxRepoEntries;

  /// Returns all configured metadata extension repositories with entry counts
  /// filtered by [allowAdult].
  Future<List<Map<String, Object?>>> listRepositories({
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    return database.metadataExtensions
        .listRepos(allowAdult: allowAdult)
        .map((repo) => repo.toJson())
        .toList(growable: false);
  }

  /// Registers a new HTTPS metadata extension repository URL and immediately
  /// attempts to sync its index.
  Future<Map<String, Object?>> addRepository({
    String? name,
    required String url,
    bool enabled = true,
    String? id,
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    final validatedUri = validateStrictPublicHttpUrl(url, httpsOnly: httpsOnly);
    if (validatedUri == null) {
      throw const ValidationError(
        'Repository url must be a valid public HTTPS URL.',
      );
    }
    final explicitName = name?.trim() ?? '';
    final hasExplicitName = explicitName.isNotEmpty;
    if (hasExplicitName &&
        (explicitName.length > 120 ||
            containsControlCharacters(explicitName))) {
      throw const ValidationError(
        'Repository name must be between 1 and 120 characters with no control characters.',
      );
    }
    final initialName = hasExplicitName
        ? explicitName
        : _deriveRepoNameFromUrl(validatedUri);
    final repoId = (id != null && id.trim().isNotEmpty)
        ? PortalSerializers.validateSafeId(id, label: 'repository id')
        : sha256Hex(validatedUri.toString()).substring(0, 16);
    final created = database.metadataExtensions.createRepo(
      id: repoId,
      name: initialName,
      url: validatedUri.toString(),
      enabled: enabled,
      now: clock(),
    );
    try {
      final syncResult = await syncRepository(
        created.id,
        overwriteNameFromIndex: !hasExplicitName,
        allowAdult: allowAdult,
      );
      final syncedRepo = syncResult['repo']! as Map<String, Object?>;
      return <String, Object?>{
        ...syncedRepo,
        'synced': syncResult['synced'] as int? ?? 0,
      };
    } on DomainError catch (error) {
      final failedRepo =
          database.metadataExtensions.getRepoById(
            created.id,
            allowAdult: allowAdult,
          ) ??
          created;
      return <String, Object?>{
        ...failedRepo.toJson(),
        'synced': 0,
        'syncError': safeErrorSummary(error.message),
      };
    } on Object catch (error) {
      final failedRepo =
          database.metadataExtensions.getRepoById(
            created.id,
            allowAdult: allowAdult,
          ) ??
          created;
      return <String, Object?>{
        ...failedRepo.toJson(),
        'synced': 0,
        'syncError': safeErrorSummary(error.toString()),
      };
    }
  }

  /// Fetches, validates, and atomically indexes up to [maxRepoEntries]
  /// metadata extensions from repository [repoId] in a single transaction.
  Future<Map<String, Object?>> syncRepository(
    String repoId, {
    bool overwriteNameFromIndex = false,
    required bool allowAdult,
  }) async {
    await ensureSeeded();
    final repo = database.metadataExtensions.getRepoById(repoId);
    if (repo == null) {
      throw NotFoundError('Extension repository "$repoId" was not found.');
    }
    final validatedUri = validateStrictPublicHttpUrl(
      repo.url,
      httpsOnly: httpsOnly,
    );
    if (validatedUri == null) {
      const message = 'Repository URL failed outbound URL policy.';
      database.metadataExtensions.setRepoError(repoId, message, now: clock());
      throw const ForbiddenError(message);
    }
    try {
      final bytes = await fetchBoundedBytes(
        validatedUri,
        maxBytes: maxRepoResponseBytes,
        label: 'Repository index',
      );
      final Object? decoded;
      try {
        decoded = jsonDecode(utf8.decode(bytes));
      } on FormatException {
        throw const ValidationError(
          'Repository index must be valid UTF-8 JSON.',
        );
      }
      final rawEntries = _extractRepoEntryList(decoded);
      if (rawEntries.length > maxRepoEntries) {
        throw ValidationError(
          'Repository index exceeds maximum of $maxRepoEntries extensions.',
        );
      }
      final now = clock();
      final validatedEntries = <MetadataRepoEntryRecord>[];
      final seenIds = <String>{};
      for (final rawEntry in rawEntries) {
        if (rawEntry is! Map) {
          throw const ValidationError(
            'Repository index entries must be JSON objects.',
          );
        }
        final entryMap = Map<String, Object?>.from(rawEntry);
        final manifest = MetadataExtensionManifest.fromJson(entryMap);
        if (manifest.apps.isNotEmpty && !manifest.apps.contains('uniseerr')) {
          continue;
        }
        if (!seenIds.add(manifest.id)) {
          throw ValidationError(
            'Duplicate extension ID "${manifest.id}" in repository index.',
          );
        }
        final rawScriptUrl =
            entryMap['scriptUrl'] ?? entryMap['downloadUrl'] ?? entryMap['url'];
        if (rawScriptUrl is! String || rawScriptUrl.trim().isEmpty) {
          throw ValidationError(
            'Extension "${manifest.id}" is missing a valid scriptUrl.',
          );
        }
        final scriptUri = _resolveAndValidateScriptUrl(
          baseUri: validatedUri,
          rawUrl: rawScriptUrl,
          extensionId: manifest.id,
        );
        final rawSha = entryMap['sha256'];
        String normalizedSha = '';
        if (rawSha != null) {
          if (rawSha is! String) {
            throw ValidationError(
              'Extension "${manifest.id}" sha256 must be a string.',
            );
          }
          normalizedSha = rawSha.trim().toLowerCase();
          if (normalizedSha.isNotEmpty &&
              !_sha256HexPattern.hasMatch(normalizedSha)) {
            throw ValidationError(
              'Extension "${manifest.id}" declares an invalid SHA-256 digest.',
            );
          }
        }
        validatedEntries.add(
          MetadataRepoEntryRecord(
            repoId: repoId,
            extensionId: manifest.id,
            name: manifest.name,
            version: manifest.version,
            description: manifest.description,
            scriptUrl: scriptUri.toString(),
            sha256: normalizedSha,
            contentRating: manifest.contentRating,
            languages: manifest.languages,
            media: manifest.media,
            hosts: manifest.hosts,
            covers: manifest.covers,
            manifest: manifest.toJson(),
            updatedAt: now,
          ),
        );
      }
      final detectedName = _extractRepoNameFromIndex(decoded);
      final shouldUpdateName =
          detectedName != null &&
          detectedName != repo.name &&
          overwriteNameFromIndex;
      database.metadataExtensions.replaceRepoEntries(
        repoId: repoId,
        entries: validatedEntries,
        now: now,
      );
      if (shouldUpdateName) {
        database.metadataExtensions.updateRepoName(
          repoId,
          detectedName,
          now: now,
        );
      }
      final updated = database.metadataExtensions.getRepoById(
        repoId,
        allowAdult: allowAdult,
      )!;
      final visibleCount = allowAdult
          ? validatedEntries.length
          : validatedEntries
                .where((entry) => entry.contentRating != 'adult')
                .length;
      return <String, Object?>{
        'repo': updated.toJson(),
        'synced': visibleCount,
      };
    } on DomainError catch (error) {
      database.metadataExtensions.setRepoError(
        repoId,
        safeErrorSummary(error.message),
        now: clock(),
      );
      rethrow;
    } on Object catch (error) {
      final safeMessage = safeErrorSummary(error.toString());
      database.metadataExtensions.setRepoError(
        repoId,
        safeMessage,
        now: clock(),
      );
      throw UpstreamError('Repository sync failed: $safeMessage');
    }
  }

  /// Deletes repository [repoId] and cascades removal of its catalog entries.
  Future<void> deleteRepository(String repoId) async {
    await ensureSeeded();
    final deleted = database.metadataExtensions.deleteRepo(repoId);
    if (!deleted) {
      throw NotFoundError('Extension repository "$repoId" was not found.');
    }
  }

  /// Downloads bytes from [uri] with streaming byte-limit enforcement so
  /// oversized scripts or repo indexes abort without buffering beyond
  /// [maxBytes].
  Future<Uint8List> fetchBoundedBytes(
    Uri uri, {
    required int maxBytes,
    required String label,
  }) async {
    final request = http.Request('GET', uri)..followRedirects = true;
    final http.StreamedResponse streamed;
    try {
      streamed = await publicHttpClient.send(request);
    } on DomainError {
      rethrow;
    } on Object catch (error) {
      throw UpstreamError(
        '$label download failed: ${safeErrorSummary(error.toString())}',
      );
    }
    if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
      final subscription = streamed.stream.listen(
        (_) {},
        onError: (Object _) {},
      );
      await subscription.cancel();
      throw UpstreamError(
        '$label request returned HTTP ${streamed.statusCode}.',
      );
    }
    final contentLength = streamed.contentLength;
    if (contentLength != null && contentLength > maxBytes) {
      final subscription = streamed.stream.listen(
        (_) {},
        onError: (Object _) {},
      );
      await subscription.cancel();
      throw ValidationError(
        '$label exceeds maximum size limit of $maxBytes bytes.',
      );
    }
    final builder = BytesBuilder(copy: false);
    try {
      await for (final chunk in streamed.stream) {
        if (builder.length + chunk.length > maxBytes) {
          throw ValidationError(
            '$label exceeds maximum size limit of $maxBytes bytes.',
          );
        }
        builder.add(chunk);
      }
    } on DomainError {
      rethrow;
    } on Object catch (error) {
      throw UpstreamError(
        '$label download failed: ${safeErrorSummary(error.toString())}',
      );
    }
    final bytes = builder.takeBytes();
    if (bytes.isEmpty) {
      throw ValidationError('$label response was empty.');
    }
    return bytes;
  }

  Uri _resolveAndValidateScriptUrl({
    required Uri baseUri,
    required String rawUrl,
    required String extensionId,
  }) {
    if (rawUrl.isEmpty ||
        containsControlCharacters(rawUrl) ||
        rawUrl.contains(r'\')) {
      throw ValidationError(
        'Extension "$extensionId" declares a disallowed scriptUrl.',
      );
    }
    final Uri resolved;
    try {
      resolved = baseUri.resolve(rawUrl.trim());
    } on FormatException {
      throw ValidationError(
        'Extension "$extensionId" declares a malformed scriptUrl.',
      );
    }
    final validated = validateStrictPublicHttpUrl(
      resolved.toString(),
      httpsOnly: httpsOnly,
    );
    if (validated == null) {
      throw ValidationError(
        'Extension "$extensionId" declares a disallowed scriptUrl.',
      );
    }
    return validated;
  }

  String _deriveRepoNameFromUrl(Uri uri) {
    final segments = uri.pathSegments;
    for (var i = segments.length - 1; i >= 0; i--) {
      var segment = segments[i].trim();
      if (segment.isEmpty) {
        continue;
      }
      if (segment.toLowerCase().endsWith('.json')) {
        segment = segment.substring(0, segment.length - 5).trim();
      }
      if (segment.isEmpty ||
          _genericRepoSegments.contains(segment.toLowerCase())) {
        continue;
      }
      final sanitized = _sanitizeDerivedRepoName(segment);
      if (sanitized != null) {
        return sanitized;
      }
    }
    return _sanitizeDerivedRepoName(uri.host) ?? 'Repository';
  }

  String? _sanitizeDerivedRepoName(String raw) {
    final cleaned = raw.replaceAll(_controlCharStripPattern, '').trim();
    if (cleaned.isEmpty) {
      return null;
    }
    return cleaned.length <= 120 ? cleaned : cleaned.substring(0, 120);
  }

  String? _extractRepoNameFromIndex(Object? decoded) {
    if (decoded is! Map) {
      return null;
    }
    final repository = decoded['repository'];
    final candidates = <Object?>[
      decoded['name'],
      decoded['repositoryName'],
      decoded['title'],
      repository is Map ? repository['name'] : null,
    ];
    for (final candidate in candidates) {
      if (candidate is! String) {
        continue;
      }
      final trimmed = candidate.trim();
      if (trimmed.isNotEmpty &&
          trimmed.length <= 120 &&
          !containsControlCharacters(trimmed)) {
        return trimmed;
      }
    }
    return null;
  }

  List<Object?> _extractRepoEntryList(Object? decoded) {
    if (decoded is List<Object?>) {
      return decoded;
    }
    if (decoded is List) {
      return List<Object?>.from(decoded);
    }
    if (decoded is Map) {
      final raw = decoded['extensions'] ?? decoded['items'];
      if (raw is List) {
        return List<Object?>.from(raw);
      }
    }
    throw const ValidationError(
      'Repository index must be a JSON array or an object with an "extensions" array.',
    );
  }
}
