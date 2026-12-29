import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/media_identity.dart';
import 'uniseerr_models.dart';

/// SQLite repository for synced library ownership records.
final class LibraryRepository {
  LibraryRepository(this._manager, {required this.hasAdultRequestForMedia});

  final SqliteDatabaseManager _manager;
  final bool Function(CanonicalMediaId mediaId) hasAdultRequestForMedia;

  Database get _database => _manager.database;

  void upsertLibraryItem({
    required CanonicalMediaId id,
    Map<String, String> canonicalIds = const <String, String>{},
    required String title,
    String? subtitle,
    required bool isAdult,
    String? instanceId,
    String? playbackUrl,
    String? coverRef,
    Map<String, Object?> capabilitiesState = const <String, Object?>{},
    DateTime? updatedAt,
  }) {
    final effectiveIsAdult = isAdult || hasAdultRequestForMedia(id);
    _database.execute(
      '''
      INSERT INTO library_items (
        media_type, provider_id, external_id, canonical_ids_json, title,
        subtitle, is_adult, instance_id, playback_url, cover_ref,
        capabilities_state_json, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(media_type, provider_id, external_id) DO UPDATE SET
        canonical_ids_json = excluded.canonical_ids_json,
        title = excluded.title,
        subtitle = excluded.subtitle,
        is_adult = MAX(library_items.is_adult, excluded.is_adult),
        instance_id = CASE
          WHEN excluded.instance_id IS NULL THEN library_items.instance_id
          WHEN excluded.instance_id = library_items.instance_id
          THEN excluded.instance_id
          WHEN library_items.instance_id IS NOT NULL
            AND library_items.capabilities_state_json NOT IN ('', '{}')
            AND excluded.capabilities_state_json IN ('', '{}')
          THEN library_items.instance_id
          WHEN library_items.instance_id IS NOT NULL
            AND library_items.playback_url IS NOT NULL
            AND excluded.playback_url IS NULL
            AND excluded.capabilities_state_json IN ('', '{}')
          THEN library_items.instance_id
          ELSE excluded.instance_id
        END,
        playback_url = CASE
          WHEN excluded.instance_id = library_items.instance_id
          THEN excluded.playback_url
          ELSE COALESCE(excluded.playback_url, library_items.playback_url)
        END,
        cover_ref = CASE
          WHEN excluded.instance_id = library_items.instance_id
          THEN excluded.cover_ref
          ELSE COALESCE(excluded.cover_ref, library_items.cover_ref)
        END,
        capabilities_state_json = CASE
          WHEN excluded.instance_id = library_items.instance_id
          THEN excluded.capabilities_state_json
          WHEN excluded.capabilities_state_json IN ('', '{}')
            AND library_items.capabilities_state_json NOT IN ('', '{}')
          THEN library_items.capabilities_state_json
          ELSE excluded.capabilities_state_json
        END,
        updated_at = excluded.updated_at;
      ''',
      <Object?>[
        id.mediaType.wireValue,
        id.providerId,
        id.externalId,
        jsonEncode(canonicalIds),
        requireNonEmptyText(title, 'title'),
        normalizeOptionalText(subtitle),
        effectiveIsAdult ? 1 : 0,
        normalizeOptionalText(instanceId),
        normalizeOptionalText(playbackUrl),
        normalizeOptionalText(coverRef),
        jsonEncode(capabilitiesState),
        sqliteUtcNow(updatedAt),
      ],
    );
  }

  /// Permanently marks a library item as adult (`is_adult = 1`).
  void ratchetLibraryItemAdult(CanonicalMediaId mediaId, {DateTime? now}) {
    _database.execute(
      '''
      UPDATE library_items
      SET is_adult = 1, updated_at = ?
      WHERE media_type = ? AND provider_id = ? AND external_id = ?
        AND is_adult = 0;
      ''',
      <Object?>[
        sqliteUtcNow(now),
        mediaId.mediaType.wireValue,
        mediaId.providerId,
        mediaId.externalId,
      ],
    );
  }

  LibraryItemRecord? getLibraryItem(CanonicalMediaId id) {
    final rows = _database.select(
      '''
      SELECT * FROM library_items
      WHERE media_type = ? AND provider_id = ? AND external_id = ?
      LIMIT 1;
      ''',
      <Object?>[id.mediaType.wireValue, id.providerId, id.externalId],
    );
    return rows.isEmpty ? null : LibraryItemRecord.fromRow(rows.first);
  }

  /// Batch-loads library items matching [mediaIds] in bounded SQLite queries.
  Map<CanonicalMediaId, LibraryItemRecord> getLibraryItemsByIds(
    Iterable<CanonicalMediaId> mediaIds,
  ) {
    final unique = mediaIds.toSet().toList(growable: false);
    if (unique.isEmpty) {
      return const <CanonicalMediaId, LibraryItemRecord>{};
    }
    final result = <CanonicalMediaId, LibraryItemRecord>{};
    const chunkSize = 200;
    for (var start = 0; start < unique.length; start += chunkSize) {
      final end = start + chunkSize < unique.length
          ? start + chunkSize
          : unique.length;
      final chunk = unique.sublist(start, end);
      final tuples = List<String>.filled(chunk.length, '(?, ?, ?)').join(', ');
      final arguments = <Object?>[
        for (final id in chunk) ...<Object?>[
          id.mediaType.wireValue,
          id.providerId,
          id.externalId,
        ],
      ];
      final rows = _database.select('''
        SELECT * FROM library_items
        WHERE (media_type, provider_id, external_id) IN ($tuples);
        ''', arguments);
      for (final row in rows) {
        final record = LibraryItemRecord.fromRow(row);
        result[record.id] = record;
      }
    }
    return result;
  }

  /// Internal ownership reconciliation lookup matching exact media keys or
  /// compatible `canonical_ids_json` / `externalIds` (including multi-season
  /// Scryer entries).
  LibraryItemRecord? findMatchingLibraryItemForRequest(
    MediaRequestRecord request,
  ) {
    final exact = getLibraryItem(request.mediaId);
    if (exact != null && exact.isAdult) {
      return exact;
    }
    final compatibleTypes = request.mediaType == MediaType.anime
        ? <Object?>[MediaType.anime.wireValue, MediaType.tv.wireValue]
        : <Object?>[request.mediaType.wireValue];
    final placeholders = List<String>.filled(
      compatibleTypes.length,
      '?',
    ).join(', ');
    final rows = _database.select(
      'SELECT * FROM library_items WHERE media_type IN ($placeholders) '
      'ORDER BY is_adult DESC, updated_at DESC;',
      compatibleTypes,
    );
    final expectedProvider = request.providerId.trim().toLowerCase();
    final expectedExternalId = request.externalId.trim();
    for (final row in rows) {
      final candidate = LibraryItemRecord.fromRow(row);
      final matchesCanonical =
          candidate.canonicalIds[expectedProvider] == expectedExternalId;
      final rawExternalIds = candidate.capabilitiesState['externalIds'];
      final matchesExternal =
          rawExternalIds is Map &&
          rawExternalIds[expectedProvider] is List &&
          (rawExternalIds[expectedProvider] as List).any(
            (entry) => entry is String && entry.trim() == expectedExternalId,
          );
      if (matchesCanonical || matchesExternal) {
        if (candidate.isAdult) {
          return candidate;
        }
        if (exact != null) {
          return exact;
        }
        return candidate;
      }
    }
    return exact;
  }

  int countLibraryItems({
    required bool allowAdult,
    MediaType? mediaType,
    String? instanceId,
    String? query,
  }) {
    final (where, arguments) = _buildLibraryWhereClause(
      allowAdult: allowAdult,
      mediaType: mediaType,
      instanceId: instanceId,
      query: query,
    );
    final rows = _database.select(
      'SELECT COUNT(*) AS count FROM library_items $where;',
      arguments,
    );
    return rows.first['count'] as int;
  }

  List<LibraryItemRecord> listLibraryItems({
    required bool allowAdult,
    MediaType? mediaType,
    String? instanceId,
    String? query,
    String sort = 'recent',
    int limit = 100,
    int offset = 0,
  }) {
    final orderBy = resolveLibrarySortOrder(sort);
    final (where, arguments) = _buildLibraryWhereClause(
      allowAdult: allowAdult,
      mediaType: mediaType,
      instanceId: instanceId,
      query: query,
    );
    arguments
      ..add(limit)
      ..add(offset);
    final rows = _database.select(
      'SELECT * FROM library_items $where ORDER BY $orderBy LIMIT ? OFFSET ?;',
      arguments,
    );
    return rows.map(LibraryItemRecord.fromRow).toList(growable: false);
  }

  /// Resolves a strict allowlisted SQL `ORDER BY` clause for library queries.
  static String resolveLibrarySortOrder(String sort) {
    return switch (sort.trim().toLowerCase()) {
      '' || 'recent' =>
        'updated_at DESC, media_type ASC, provider_id ASC, external_id ASC',
      'title_asc' => 'title COLLATE NOCASE ASC, media_type ASC, provider_id ASC, external_id ASC',
      'title_desc' => 'title COLLATE NOCASE DESC, media_type ASC, provider_id ASC, external_id ASC',
      _ => throw const ValidationError(
        'Query parameter "sort" must be one of: recent, title_asc, title_desc.',
      ),
    };
  }

  static (String, List<Object?>) _buildLibraryWhereClause({
    required bool allowAdult,
    MediaType? mediaType,
    String? instanceId,
    String? query,
  }) {
    final clauses = <String>[];
    final arguments = <Object?>[];
    if (!allowAdult) {
      clauses.add(
        'is_adult = 0 AND NOT EXISTS ('
        'SELECT 1 FROM media_requests mr '
        'WHERE mr.media_type = library_items.media_type '
        'AND mr.provider_id = library_items.provider_id '
        'AND mr.external_id = library_items.external_id '
        'AND mr.is_adult = 1'
        ')',
      );
    }
    if (mediaType != null) {
      clauses.add('media_type = ?');
      arguments.add(mediaType.wireValue);
    }
    if (instanceId != null) {
      clauses.add('instance_id = ?');
      arguments.add(instanceId);
    }
    final trimmedQuery = query?.trim();
    if (trimmedQuery != null && trimmedQuery.isNotEmpty) {
      final likePattern = '%${escapeSqlLikePattern(trimmedQuery)}%';
      clauses.add(
        r"(title LIKE ? ESCAPE '\' OR COALESCE(subtitle, '') LIKE ? ESCAPE '\' OR external_id LIKE ? ESCAPE '\')",
      );
      arguments
        ..add(likePattern)
        ..add(likePattern)
        ..add(likePattern);
    }
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
    return (where, arguments);
  }
}
