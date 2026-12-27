import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/media_identity.dart';
import 'storage_helpers.dart';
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
        instance_id = excluded.instance_id,
        playback_url = excluded.playback_url,
        cover_ref = excluded.cover_ref,
        capabilities_state_json = excluded.capabilities_state_json,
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

  List<LibraryItemRecord> listLibraryItems({
    required bool allowAdult,
    MediaType? mediaType,
    String? instanceId,
    int limit = 100,
    int offset = 0,
  }) {
    final clauses = <String>[];
    final arguments = <Object?>[];
    if (!allowAdult) {
      clauses.add('is_adult = 0');
    }
    if (mediaType != null) {
      clauses.add('media_type = ?');
      arguments.add(mediaType.wireValue);
    }
    if (instanceId != null) {
      clauses.add('instance_id = ?');
      arguments.add(instanceId);
    }
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
    arguments
      ..add(limit)
      ..add(offset);
    final rows = _database.select(
      'SELECT * FROM library_items $where ORDER BY updated_at DESC LIMIT ? OFFSET ?;',
      arguments,
    );
    return rows.map(LibraryItemRecord.fromRow).toList(growable: false);
  }
}
