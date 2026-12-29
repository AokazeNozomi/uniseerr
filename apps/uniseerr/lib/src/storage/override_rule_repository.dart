import 'dart:convert';

import 'package:meta/meta.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/media_identity.dart';
import 'uniseerr_models.dart';

/// Declarative matching criteria stored in `override_rules.conditions_json`.
///
/// Every non-empty list and non-null flag must match for the rule to apply.
@immutable
final class OverrideRuleConditions {
  OverrideRuleConditions({
    List<String> mediaTypes = const <String>[],
    List<String> providerIds = const <String>[],
    List<String> genres = const <String>[],
    List<String> languages = const <String>[],
    List<int> userIds = const <int>[],
    this.isAdult,
    this.is4k,
  }) : mediaTypes = List<String>.unmodifiable(
         _normalizeLowerUnique(mediaTypes),
       ),
       providerIds = List<String>.unmodifiable(
         _normalizeLowerUnique(providerIds),
       ),
       genres = List<String>.unmodifiable(_normalizeTrimUnique(genres)),
       languages = List<String>.unmodifiable(_normalizeLowerUnique(languages)),
       userIds = List<int>.unmodifiable(userIds.toSet().toList());

  factory OverrideRuleConditions.fromJson(Map<String, Object?> json) {
    return OverrideRuleConditions(
      mediaTypes: _stringList(json['mediaTypes']),
      providerIds: _stringList(json['providerIds']),
      genres: _stringList(json['genres']),
      languages: _stringList(json['languages']),
      userIds: _intList(json['userIds']),
      isAdult: json['isAdult'] is bool ? json['isAdult'] as bool : null,
      is4k: json['is4k'] is bool ? json['is4k'] as bool : null,
    );
  }

  final List<String> mediaTypes;
  final List<String> providerIds;
  final List<String> genres;
  final List<String> languages;
  final List<int> userIds;
  final bool? isAdult;
  final bool? is4k;

  /// Returns `true` when every configured condition matches the candidate
  /// request attributes (case-insensitively for strings).
  bool matches({
    required MediaType mediaType,
    required String providerId,
    List<String> genres = const <String>[],
    List<String> languages = const <String>[],
    required int userId,
    required bool isAdult,
    required bool is4k,
  }) {
    if (mediaTypes.isNotEmpty &&
        !mediaTypes.contains(mediaType.wireValue.toLowerCase())) {
      return false;
    }
    if (providerIds.isNotEmpty &&
        !providerIds.contains(providerId.trim().toLowerCase())) {
      return false;
    }
    if (this.genres.isNotEmpty) {
      final candidateGenres = genres
          .map((genre) => genre.trim().toLowerCase())
          .where((genre) => genre.isNotEmpty)
          .toSet();
      final ruleGenres = this.genres.map((genre) => genre.toLowerCase());
      if (!ruleGenres.any(candidateGenres.contains)) {
        return false;
      }
    }
    if (this.languages.isNotEmpty) {
      final candidateLanguages = languages
          .map((lang) => lang.trim().toLowerCase())
          .where((lang) => lang.isNotEmpty)
          .toSet();
      if (!this.languages.any(candidateLanguages.contains)) {
        return false;
      }
    }
    if (userIds.isNotEmpty && !userIds.contains(userId)) {
      return false;
    }
    if (this.isAdult != null && this.isAdult != isAdult) {
      return false;
    }
    if (this.is4k != null && this.is4k != is4k) {
      return false;
    }
    return true;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'mediaTypes': mediaTypes,
    'providerIds': providerIds,
    'genres': genres,
    'languages': languages,
    'userIds': userIds,
    'isAdult': ?isAdult,
    'is4k': ?is4k,
  };
}

/// Request routing overrides stored in `override_rules.actions_json`.
@immutable
final class OverrideRuleActions {
  OverrideRuleActions({
    this.targetInstanceId,
    this.qualityProfileId,
    this.rootFolderPath,
    List<String> tags = const <String>[],
    this.translate,
  }) : tags = List<String>.unmodifiable(_normalizeTrimUnique(tags));

  factory OverrideRuleActions.fromJson(Map<String, Object?> json) {
    return OverrideRuleActions(
      targetInstanceId: normalizeOptionalText(
        json['targetInstanceId'] is String
            ? json['targetInstanceId'] as String
            : null,
      ),
      qualityProfileId: normalizeOptionalText(
        json['qualityProfileId'] is String
            ? json['qualityProfileId'] as String
            : null,
      ),
      rootFolderPath: normalizeOptionalText(
        json['rootFolderPath'] is String
            ? json['rootFolderPath'] as String
            : null,
      ),
      tags: _stringList(json['tags']),
      translate: json['translate'] is bool ? json['translate'] as bool : null,
    );
  }

  final String? targetInstanceId;
  final String? qualityProfileId;
  final String? rootFolderPath;
  final List<String> tags;
  final bool? translate;

  Map<String, Object?> toJson() => <String, Object?>{
    if (targetInstanceId != null) 'targetInstanceId': targetInstanceId,
    if (qualityProfileId != null) 'qualityProfileId': qualityProfileId,
    if (rootFolderPath != null) 'rootFolderPath': rootFolderPath,
    'tags': tags,
    'translate': ?translate,
  };
}

/// Stored row from `override_rules`.
@immutable
final class OverrideRuleRecord {
  const OverrideRuleRecord({
    required this.id,
    required this.name,
    required this.priority,
    required this.enabled,
    required this.conditions,
    required this.actions,
    required this.createdAt,
    required this.updatedAt,
  });

  factory OverrideRuleRecord.fromRow(Row row) {
    return OverrideRuleRecord(
      id: row['id'] as int,
      name: row['name'] as String,
      priority: row['priority'] as int,
      enabled: (row['enabled'] as int) != 0,
      conditions: OverrideRuleConditions.fromJson(
        decodeJsonMap(row['conditions_json'] as String),
      ),
      actions: OverrideRuleActions.fromJson(
        decodeJsonMap(row['actions_json'] as String),
      ),
      createdAt: DateTime.parse(row['created_at'] as String).toUtc(),
      updatedAt: DateTime.parse(row['updated_at'] as String).toUtc(),
    );
  }

  final int id;
  final String name;
  final int priority;
  final bool enabled;
  final OverrideRuleConditions conditions;
  final OverrideRuleActions actions;
  final DateTime createdAt;
  final DateTime updatedAt;
}

/// SQLite repository for `override_rules`.
final class OverrideRuleRepository {
  OverrideRuleRepository(this._manager);

  final SqliteDatabaseManager _manager;

  Database get _database => _manager.database;

  List<OverrideRuleRecord> listRules({bool? enabled}) {
    final rows = enabled == null
        ? _database.select('''
            SELECT * FROM override_rules
            ORDER BY priority ASC, id ASC;
            ''')
        : _database.select(
            '''
            SELECT * FROM override_rules
            WHERE enabled = ?
            ORDER BY priority ASC, id ASC;
            ''',
            <Object?>[enabled ? 1 : 0],
          );
    return rows.map(OverrideRuleRecord.fromRow).toList(growable: false);
  }

  OverrideRuleRecord? getRuleById(int ruleId) => _selectById(_database, ruleId);

  OverrideRuleRecord createRule({
    required String name,
    required int priority,
    required bool enabled,
    required OverrideRuleConditions conditions,
    required OverrideRuleActions actions,
    DateTime? now,
  }) {
    final timestamp = sqliteUtcNow(now);
    return _manager.runInImmediateTransaction((database) {
      database.execute(
        '''
        INSERT INTO override_rules (
          name, priority, enabled, conditions_json, actions_json,
          created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?);
        ''',
        <Object?>[
          requireNonEmptyText(name, 'name'),
          priority,
          enabled ? 1 : 0,
          jsonEncode(conditions.toJson()),
          jsonEncode(actions.toJson()),
          timestamp,
          timestamp,
        ],
      );
      return _selectById(database, database.lastInsertRowId)!;
    });
  }

  OverrideRuleRecord updateRule(
    int ruleId, {
    String? name,
    int? priority,
    bool? enabled,
    OverrideRuleConditions? conditions,
    OverrideRuleActions? actions,
    DateTime? now,
  }) {
    final timestamp = sqliteUtcNow(now);
    return _manager.runInImmediateTransaction((database) {
      final existing = _selectById(database, ruleId);
      if (existing == null) {
        throw NotFoundError('Override rule $ruleId was not found.');
      }
      database.execute(
        '''
        UPDATE override_rules
        SET name = ?,
            priority = ?,
            enabled = ?,
            conditions_json = ?,
            actions_json = ?,
            updated_at = ?
        WHERE id = ?;
        ''',
        <Object?>[
          name != null ? requireNonEmptyText(name, 'name') : existing.name,
          priority ?? existing.priority,
          (enabled ?? existing.enabled) ? 1 : 0,
          jsonEncode((conditions ?? existing.conditions).toJson()),
          jsonEncode((actions ?? existing.actions).toJson()),
          timestamp,
          ruleId,
        ],
      );
      return _selectById(database, ruleId)!;
    });
  }

  bool deleteRule(int ruleId) {
    _database.execute('DELETE FROM override_rules WHERE id = ?;', <Object?>[
      ruleId,
    ]);
    return _database.updatedRows > 0;
  }

  static OverrideRuleRecord? _selectById(Database database, int ruleId) {
    final rows = database.select(
      'SELECT * FROM override_rules WHERE id = ? LIMIT 1;',
      <Object?>[ruleId],
    );
    return rows.isEmpty ? null : OverrideRuleRecord.fromRow(rows.first);
  }
}

List<String> _normalizeLowerUnique(List<String> values) {
  final seen = <String>{};
  final result = <String>[];
  for (final raw in values) {
    final normalized = raw.trim().toLowerCase();
    if (normalized.isNotEmpty && seen.add(normalized)) {
      result.add(normalized);
    }
  }
  return result;
}

List<String> _normalizeTrimUnique(List<String> values) {
  final seen = <String>{};
  final result = <String>[];
  for (final raw in values) {
    final trimmed = raw.trim();
    final key = trimmed.toLowerCase();
    if (trimmed.isNotEmpty && seen.add(key)) {
      result.add(trimmed);
    }
  }
  return result;
}

List<String> _stringList(Object? value) {
  if (value is! List) {
    return const <String>[];
  }
  return <String>[
    for (final entry in value)
      if (entry is String && entry.trim().isNotEmpty) entry.trim(),
  ];
}

List<int> _intList(Object? value) {
  if (value is! List) {
    return const <int>[];
  }
  return <int>[
    for (final entry in value)
      if (entry is int && entry > 0) entry,
  ];
}
