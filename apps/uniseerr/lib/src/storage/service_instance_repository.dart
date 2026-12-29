import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/media_identity.dart';
import 'uniseerr_models.dart';

/// SQLite repository for configured external `*arr` and media-server instances,
/// enforcing the origin-change secret confirmation guard.
final class ServiceInstanceRepository {
  ServiceInstanceRepository(this._manager);

  final SqliteDatabaseManager _manager;

  Database get _database => _manager.database;

  ServiceInstanceRecord createInstance({
    required String id,
    required ServiceInstanceKind kind,
    required String name,
    required String baseUrl,
    String? publicUrl,
    String? apiKey,
    String? webhookSecret,
    List<MediaType> mediaTypes = const <MediaType>[],
    bool isAdult = false,
    bool enabled = true,
    String? defaultRootFolder,
    int? defaultQualityProfileId,
    Map<String, Object?> extra = const <String, Object?>{},
    DateTime? now,
  }) {
    final cleanId = requireNonEmptyText(id, 'id');
    final cleanName = requireNonEmptyText(name, 'name');
    final cleanBaseUrl = requireNonEmptyText(baseUrl, 'baseUrl');
    if (normalizeOrigin(cleanBaseUrl) == null) {
      throw const ValidationError('Invalid service instance base URL.');
    }
    final cleanPublicUrl = normalizeOptionalText(publicUrl);
    if (cleanPublicUrl != null && normalizeOrigin(cleanPublicUrl) == null) {
      throw const ValidationError('Invalid service instance public URL.');
    }
    final timestamp = sqliteUtcNow(now);
    try {
      _database.execute(
        '''
        INSERT INTO service_instances (
          id, kind, name, base_url, public_url, api_key, webhook_secret,
          media_types_json, is_adult, enabled, default_root_folder,
          default_quality_profile_id, extra_json, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        ''',
        <Object?>[
          cleanId,
          kind.wireValue,
          cleanName,
          cleanBaseUrl,
          cleanPublicUrl,
          normalizeOptionalText(apiKey),
          normalizeOptionalText(webhookSecret),
          jsonEncode(mediaTypes.map((type) => type.wireValue).toList()),
          isAdult ? 1 : 0,
          enabled ? 1 : 0,
          normalizeOptionalText(defaultRootFolder),
          defaultQualityProfileId,
          jsonEncode(extra),
          timestamp,
          timestamp,
        ],
      );
    } on SqliteException catch (error) {
      if (error.extendedResultCode == 2067 || error.resultCode == 19) {
        throw ConflictError('Service instance "$cleanId" already exists.');
      }
      rethrow;
    }
    return getInstanceById(cleanId)!;
  }

  ServiceInstanceRecord? getInstanceById(String id) =>
      _selectById(_database, id);

  /// Batch-loads service instances matching [instanceIds] in bounded queries.
  Map<String, ServiceInstanceRecord> getInstancesByIds(
    Iterable<String> instanceIds,
  ) {
    final unique = instanceIds.toSet().toList(growable: false);
    if (unique.isEmpty) {
      return const <String, ServiceInstanceRecord>{};
    }
    final result = <String, ServiceInstanceRecord>{};
    const chunkSize = 500;
    for (var start = 0; start < unique.length; start += chunkSize) {
      final end = start + chunkSize < unique.length
          ? start + chunkSize
          : unique.length;
      final chunk = unique.sublist(start, end);
      final placeholders = List<String>.filled(chunk.length, '?').join(', ');
      final rows = _database.select(
        'SELECT * FROM service_instances WHERE id IN ($placeholders);',
        chunk,
      );
      for (final row in rows) {
        final record = ServiceInstanceRecord.fromRow(row);
        result[record.id] = record;
      }
    }
    return result;
  }

  List<ServiceInstanceRecord> listInstances({
    ServiceInstanceKind? kind,
    bool? enabled,
  }) {
    final clauses = <String>[];
    final arguments = <Object?>[];
    if (kind != null) {
      clauses.add('kind = ?');
      arguments.add(kind.wireValue);
    }
    if (enabled != null) {
      clauses.add('enabled = ?');
      arguments.add(enabled ? 1 : 0);
    }
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
    final rows = _database.select(
      'SELECT * FROM service_instances $where ORDER BY name ASC, id ASC;',
      arguments,
    );
    return rows.map(ServiceInstanceRecord.fromRow).toList(growable: false);
  }

  /// Updates a service instance while enforcing the origin-change secret guard:
  /// changing `baseUrl` to a different origin fails unless existing secrets
  /// (`apiKey` and `webhookSecret`) are each explicitly re-supplied or cleared.
  ServiceInstanceRecord updateInstance(
    String id, {
    String? name,
    String? baseUrl,
    String? publicUrl,
    bool clearPublicUrl = false,
    String? apiKey,
    bool clearApiKey = false,
    String? webhookSecret,
    bool clearWebhookSecret = false,
    List<MediaType>? mediaTypes,
    bool? isAdult,
    bool? enabled,
    String? defaultRootFolder,
    bool clearDefaultRootFolder = false,
    int? defaultQualityProfileId,
    bool clearDefaultQualityProfileId = false,
    Map<String, Object?>? extra,
    DateTime? now,
  }) {
    if (clearApiKey && apiKey != null && apiKey.trim().isNotEmpty) {
      throw const ValidationError(
        'Cannot simultaneously supply and clear apiKey.',
      );
    }
    if (clearWebhookSecret &&
        webhookSecret != null &&
        webhookSecret.trim().isNotEmpty) {
      throw const ValidationError(
        'Cannot simultaneously supply and clear webhookSecret.',
      );
    }
    if (apiKey != null && apiKey.trim().isEmpty) {
      throw const ValidationError(
        'Supply a non-empty apiKey or pass clearApiKey: true.',
      );
    }
    if (webhookSecret != null && webhookSecret.trim().isEmpty) {
      throw const ValidationError(
        'Supply a non-empty webhookSecret or pass clearWebhookSecret: true.',
      );
    }

    final timestamp = sqliteUtcNow(now);
    return _manager.runInImmediateTransaction((database) {
      final existing = _selectById(database, id);
      if (existing == null) {
        throw NotFoundError('Service instance "$id" was not found.');
      }

      final nextBaseUrl = baseUrl != null
          ? requireNonEmptyText(baseUrl, 'baseUrl')
          : existing.baseUrl;
      final nextOrigin = normalizeOrigin(nextBaseUrl);
      if (nextOrigin == null) {
        throw const ValidationError('Invalid service instance base URL.');
      }
      final existingOrigin = normalizeOrigin(existing.baseUrl);
      final originChanged =
          existingOrigin == null || nextOrigin != existingOrigin;

      if (originChanged) {
        final hasApiKey =
            existing.apiKey != null && existing.apiKey!.isNotEmpty;
        final hasWebhookSecret =
            existing.webhookSecret != null &&
            existing.webhookSecret!.isNotEmpty;
        final apiKeyHandled = !hasApiKey || clearApiKey || apiKey != null;
        final webhookSecretHandled =
            !hasWebhookSecret || clearWebhookSecret || webhookSecret != null;
        if (!apiKeyHandled || !webhookSecretHandled) {
          throw const ValidationError(
            'Changing base_url to a different origin requires explicitly '
            're-supplying or clearing api_key and webhook_secret.',
            code: 'origin_change_requires_secret_confirmation',
          );
        }
      }

      final nextPublicUrl = clearPublicUrl
          ? null
          : (normalizeOptionalText(publicUrl) ?? existing.publicUrl);
      if (nextPublicUrl != null && normalizeOrigin(nextPublicUrl) == null) {
        throw const ValidationError('Invalid service instance public URL.');
      }

      final nextApiKey = clearApiKey
          ? null
          : (normalizeOptionalText(apiKey) ?? existing.apiKey);
      final nextWebhookSecret = clearWebhookSecret
          ? null
          : (normalizeOptionalText(webhookSecret) ?? existing.webhookSecret);
      final nextMediaTypes = mediaTypes ?? existing.mediaTypes;

      database.execute(
        '''
        UPDATE service_instances SET
          name = ?,
          base_url = ?,
          public_url = ?,
          api_key = ?,
          webhook_secret = ?,
          media_types_json = ?,
          is_adult = ?,
          enabled = ?,
          default_root_folder = ?,
          default_quality_profile_id = ?,
          extra_json = ?,
          updated_at = ?
        WHERE id = ?;
        ''',
        <Object?>[
          name != null ? requireNonEmptyText(name, 'name') : existing.name,
          nextBaseUrl,
          nextPublicUrl,
          nextApiKey,
          nextWebhookSecret,
          jsonEncode(nextMediaTypes.map((type) => type.wireValue).toList()),
          (isAdult ?? existing.isAdult) ? 1 : 0,
          (enabled ?? existing.enabled) ? 1 : 0,
          clearDefaultRootFolder
              ? null
              : (normalizeOptionalText(defaultRootFolder) ??
                    existing.defaultRootFolder),
          clearDefaultQualityProfileId
              ? null
              : (defaultQualityProfileId ?? existing.defaultQualityProfileId),
          jsonEncode(extra ?? existing.extra),
          timestamp,
          id,
        ],
      );
      return _selectById(database, id)!;
    });
  }

  bool deleteInstance(String id) {
    _database.execute('DELETE FROM service_instances WHERE id = ?;', <Object?>[
      id,
    ]);
    return _database.updatedRows > 0;
  }

  static ServiceInstanceRecord? _selectById(Database database, String id) {
    final rows = database.select(
      'SELECT * FROM service_instances WHERE id = ? LIMIT 1;',
      <Object?>[id],
    );
    return rows.isEmpty ? null : ServiceInstanceRecord.fromRow(rows.first);
  }
}
