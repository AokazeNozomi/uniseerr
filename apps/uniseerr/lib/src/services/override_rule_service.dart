import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/adult_policy.dart';
import '../domain/media_identity.dart';
import '../storage/override_rule_repository.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'portal_serializers.dart';

/// Manages priority-ordered request routing override rules and enforces
/// [AdultPolicy] fail-closed target instance guards.
class OverrideRuleService {
  OverrideRuleService({required this.database, DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  static const int maxNameLength = 200;
  static const int defaultPriority = 100;

  final UniseerrDatabase database;
  final DateTime Function() _clock;

  OverrideRuleRepository get _repository => database.overrideRules;

  /// Lists override rules ordered by ascending priority, then ID, hiding
  /// adult-scoped rules when [allowAdult] is `false`.
  List<Map<String, Object?>> listRules({required bool allowAdult}) {
    final rules = _repository.listRules();
    final instancesById = database.instances.getInstancesByIds(
      rules
          .map((rule) => rule.actions.targetInstanceId)
          .whereType<String>()
          .where((id) => id.isNotEmpty),
    );
    return rules
        .where((rule) => allowAdult || !_isRuleAdult(rule, instancesById))
        .map(_serializeRule)
        .toList(growable: false);
  }

  /// Evaluates enabled override rules ordered by ascending priority (then ID)
  /// and returns the actions of the first eligible matching rule.
  ///
  /// Fail-closed [AdultPolicy] guard: any rule targeting an `isAdult` instance
  /// (or requiring `isAdult == true`) is skipped when [allowAdult] is `false`.
  OverrideRuleActions? evaluateFirstMatch({
    required MediaType mediaType,
    required String providerId,
    List<String> genres = const <String>[],
    List<String> languages = const <String>[],
    required int userId,
    required bool isAdult,
    required bool is4k,
    required bool allowAdult,
  }) {
    final enabledRules = _repository.listRules(enabled: true);
    for (final rule in enabledRules) {
      if (rule.conditions.isAdult == true && !allowAdult) {
        continue;
      }
      if (!rule.conditions.matches(
        mediaType: mediaType,
        providerId: providerId,
        genres: genres,
        languages: languages,
        userId: userId,
        isAdult: isAdult,
        is4k: is4k,
      )) {
        continue;
      }
      final targetId = rule.actions.targetInstanceId;
      if (targetId != null) {
        final instance = database.instances.getInstanceById(targetId);
        if (instance == null || !instance.enabled) {
          continue;
        }
        if (instance.isAdult && !allowAdult) {
          continue;
        }
      }
      return rule.actions;
    }
    return null;
  }

  /// Creates a new override rule after strict validation and [AdultPolicy]
  /// checks on `targetInstanceId`.
  Map<String, Object?> createRule({
    required UserRecord admin,
    required bool serverAllowAdult,
    required Map<String, Object?> payload,
  }) {
    if (admin.role != UserRole.admin) {
      throw const ForbiddenError('Administrator privileges required.');
    }
    final name = _validateName(payload['name']);
    final priority = payload.containsKey('priority')
        ? _validatePriority(payload['priority'])
        : defaultPriority;
    final enabled = payload.containsKey('enabled')
        ? _validateBool(payload['enabled'], 'enabled')
        : true;
    final conditions = payload.containsKey('conditions')
        ? _parseConditions(payload['conditions'])
        : OverrideRuleConditions();
    final actions = payload.containsKey('actions')
        ? _parseActions(payload['actions'])
        : OverrideRuleActions();

    _guardAdultCondition(
      conditions,
      admin: admin,
      serverAllowAdult: serverAllowAdult,
    );
    _validateTargetInstance(
      actions.targetInstanceId,
      admin: admin,
      serverAllowAdult: serverAllowAdult,
    );

    final created = _repository.createRule(
      name: name,
      priority: priority,
      enabled: enabled,
      conditions: conditions,
      actions: actions,
      now: _clock(),
    );
    return _serializeRule(created);
  }

  /// Updates an existing override rule after strict validation and
  /// [AdultPolicy] checks.
  Map<String, Object?> updateRule({
    required UserRecord admin,
    required bool serverAllowAdult,
    required int ruleId,
    required Map<String, Object?> payload,
  }) {
    if (admin.role != UserRole.admin) {
      throw const ForbiddenError('Administrator privileges required.');
    }
    final existing = _repository.getRuleById(ruleId);
    if (existing == null) {
      throw NotFoundError('Override rule $ruleId was not found.');
    }
    _guardExistingAdultRule(
      existing,
      admin: admin,
      serverAllowAdult: serverAllowAdult,
    );

    final name = payload.containsKey('name')
        ? _validateName(payload['name'])
        : null;
    final priority = payload.containsKey('priority')
        ? _validatePriority(payload['priority'])
        : null;
    final enabled = payload.containsKey('enabled')
        ? _validateBool(payload['enabled'], 'enabled')
        : null;
    final conditions = payload.containsKey('conditions')
        ? _parseConditions(payload['conditions'])
        : null;
    final actions = payload.containsKey('actions')
        ? _parseActions(payload['actions'])
        : null;

    if (conditions != null) {
      _guardAdultCondition(
        conditions,
        admin: admin,
        serverAllowAdult: serverAllowAdult,
      );
    }
    if (actions != null) {
      _validateTargetInstance(
        actions.targetInstanceId,
        admin: admin,
        serverAllowAdult: serverAllowAdult,
      );
    }

    final updated = _repository.updateRule(
      ruleId,
      name: name,
      priority: priority,
      enabled: enabled,
      conditions: conditions,
      actions: actions,
      now: _clock(),
    );
    return _serializeRule(updated);
  }

  /// Deletes an override rule after enforcing admin RBAC and [AdultPolicy]
  /// guards on adult-targeting rules.
  void deleteRule({
    required UserRecord admin,
    required bool serverAllowAdult,
    required int ruleId,
  }) {
    if (admin.role != UserRole.admin) {
      throw const ForbiddenError('Administrator privileges required.');
    }
    final existing = _repository.getRuleById(ruleId);
    if (existing == null) {
      throw NotFoundError('Override rule $ruleId was not found.');
    }
    _guardExistingAdultRule(
      existing,
      admin: admin,
      serverAllowAdult: serverAllowAdult,
    );
    final deleted = _repository.deleteRule(ruleId);
    if (!deleted) {
      throw NotFoundError('Override rule $ruleId was not found.');
    }
  }

  bool _isRuleAdult(
    OverrideRuleRecord rule, [
    Map<String, ServiceInstanceRecord>? instancesById,
  ]) {
    if (rule.conditions.isAdult == true) {
      return true;
    }
    final targetId = rule.actions.targetInstanceId;
    if (targetId == null) {
      return false;
    }
    final instance = instancesById != null
        ? instancesById[targetId]
        : database.instances.getInstanceById(targetId);
    return instance?.isAdult ?? false;
  }

  void _guardAdultCondition(
    OverrideRuleConditions conditions, {
    required UserRecord admin,
    required bool serverAllowAdult,
  }) {
    if (conditions.isAdult == true &&
        !AdultPolicy.effectiveAllowAdult(
          serverAllowAdult: serverAllowAdult,
          userAllowAdult: admin.allowAdult,
        )) {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }
  }

  void _guardExistingAdultRule(
    OverrideRuleRecord existing, {
    required UserRecord admin,
    required bool serverAllowAdult,
  }) {
    if (_isRuleAdult(existing) &&
        !AdultPolicy.effectiveAllowAdult(
          serverAllowAdult: serverAllowAdult,
          userAllowAdult: admin.allowAdult,
        )) {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }
  }

  void _validateTargetInstance(
    String? targetInstanceId, {
    required UserRecord admin,
    required bool serverAllowAdult,
  }) {
    if (targetInstanceId == null) {
      return;
    }
    final instance = database.instances.getInstanceById(targetInstanceId);
    if (instance == null) {
      throw ValidationError(
        'Target service instance "$targetInstanceId" was not found.',
      );
    }
    if (!instance.enabled) {
      throw ValidationError(
        'Target service instance "$targetInstanceId" is disabled.',
      );
    }
    if (instance.isAdult &&
        !AdultPolicy.effectiveAllowAdult(
          serverAllowAdult: serverAllowAdult,
          userAllowAdult: admin.allowAdult,
        )) {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }
    if (instance.kind == ServiceInstanceKind.jellyfin ||
        instance.kind == ServiceInstanceKind.komga ||
        instance.kind == ServiceInstanceKind.shoko) {
      throw ValidationError(
        'Read-only media server "${instance.kind.wireValue}" cannot accept requests.',
      );
    }
  }

  Map<String, Object?> _serializeRule(OverrideRuleRecord rule) =>
      <String, Object?>{
        'id': '${rule.id}',
        'name': rule.name,
        'priority': rule.priority,
        'enabled': rule.enabled,
        'conditions': rule.conditions.toJson(),
        'actions': rule.actions.toJson(),
        'createdAt': rule.createdAt.toUtc().toIso8601String(),
        'updatedAt': rule.updatedAt.toUtc().toIso8601String(),
      };

  static String _validateName(Object? raw) {
    if (raw is! String) {
      throw const ValidationError('Field "name" must be a non-empty string.');
    }
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      throw const ValidationError('Field "name" must not be empty.');
    }
    if (trimmed.length > maxNameLength) {
      throw const ValidationError(
        'Field "name" must be $maxNameLength characters or fewer.',
      );
    }
    return trimmed;
  }

  static int _validatePriority(Object? raw) {
    if (raw is! int) {
      throw const ValidationError('Field "priority" must be an integer.');
    }
    return raw;
  }

  static bool _validateBool(Object? raw, String fieldName) {
    if (raw is! bool) {
      throw ValidationError('Field "$fieldName" must be a boolean.');
    }
    return raw;
  }

  static OverrideRuleConditions _parseConditions(Object? raw) {
    if (raw is! Map) {
      throw const ValidationError('Field "conditions" must be an object.');
    }
    final map = Map<String, Object?>.from(raw);
    final rawMediaTypes = _parseStringList(
      map,
      'mediaTypes',
      containerName: 'conditions',
    );
    final validMediaTypes = <String>[
      for (final rawType in rawMediaTypes)
        PortalSerializers.parseMediaType(rawType).wireValue,
    ];
    final providerIds = _parseStringList(
      map,
      'providerIds',
      containerName: 'conditions',
    );
    final genres = _parseStringList(map, 'genres', containerName: 'conditions');
    final languages = _parseStringList(
      map,
      'languages',
      containerName: 'conditions',
    );
    final userIds = _parsePositiveIntList(
      map,
      'userIds',
      containerName: 'conditions',
    );
    final isAdult = _parseOptionalBool(
      map,
      'isAdult',
      containerName: 'conditions',
    );
    final is4k = _parseOptionalBool(map, 'is4k', containerName: 'conditions');

    return OverrideRuleConditions(
      mediaTypes: validMediaTypes,
      providerIds: providerIds,
      genres: genres,
      languages: languages,
      userIds: userIds,
      isAdult: isAdult,
      is4k: is4k,
    );
  }

  static OverrideRuleActions _parseActions(Object? raw) {
    if (raw is! Map) {
      throw const ValidationError('Field "actions" must be an object.');
    }
    final map = Map<String, Object?>.from(raw);
    final targetInstanceId = _parseOptionalNonEmptyString(
      map,
      'targetInstanceId',
      containerName: 'actions',
    );
    final qualityProfileId = _parseOptionalProfileId(
      map,
      'qualityProfileId',
      containerName: 'actions',
    );
    final rootFolderPath = _parseOptionalNonEmptyString(
      map,
      'rootFolderPath',
      containerName: 'actions',
    );
    final tags = _parseStringList(map, 'tags', containerName: 'actions');
    final translate = _parseOptionalBool(
      map,
      'translate',
      containerName: 'actions',
    );

    return OverrideRuleActions(
      targetInstanceId: targetInstanceId,
      qualityProfileId: qualityProfileId,
      rootFolderPath: rootFolderPath,
      tags: tags,
      translate: translate,
    );
  }

  static List<String> _parseStringList(
    Map<String, Object?> map,
    String key, {
    required String containerName,
  }) {
    if (!map.containsKey(key) || map[key] == null) {
      return const <String>[];
    }
    final raw = map[key];
    if (raw is! List) {
      throw ValidationError(
        'Field "$containerName.$key" must be an array of strings.',
      );
    }
    final result = <String>[];
    for (final entry in raw) {
      if (entry is! String || entry.trim().isEmpty) {
        throw ValidationError(
          'Field "$containerName.$key" entries must be non-empty strings.',
        );
      }
      result.add(entry.trim());
    }
    return result;
  }

  static List<int> _parsePositiveIntList(
    Map<String, Object?> map,
    String key, {
    required String containerName,
  }) {
    if (!map.containsKey(key) || map[key] == null) {
      return const <int>[];
    }
    final raw = map[key];
    if (raw is! List) {
      throw ValidationError(
        'Field "$containerName.$key" must be an array of positive integers.',
      );
    }
    final result = <int>[];
    for (final entry in raw) {
      if (entry is! int || entry <= 0) {
        throw ValidationError(
          'Field "$containerName.$key" entries must be positive integers.',
        );
      }
      result.add(entry);
    }
    return result;
  }

  static bool? _parseOptionalBool(
    Map<String, Object?> map,
    String key, {
    required String containerName,
  }) {
    if (!map.containsKey(key) || map[key] == null) {
      return null;
    }
    final raw = map[key];
    if (raw is! bool) {
      throw ValidationError(
        'Field "$containerName.$key" must be a boolean or null.',
      );
    }
    return raw;
  }

  static String? _parseOptionalNonEmptyString(
    Map<String, Object?> map,
    String key, {
    required String containerName,
  }) {
    if (!map.containsKey(key) || map[key] == null) {
      return null;
    }
    final raw = map[key];
    if (raw is! String || raw.trim().isEmpty) {
      throw ValidationError(
        'Field "$containerName.$key" must be a non-empty string or null.',
      );
    }
    return raw.trim();
  }

  static String? _parseOptionalProfileId(
    Map<String, Object?> map,
    String key, {
    required String containerName,
  }) {
    if (!map.containsKey(key) || map[key] == null) {
      return null;
    }
    final raw = map[key];
    if (raw is int && raw > 0) {
      return '$raw';
    }
    if (raw is String && raw.trim().isNotEmpty) {
      return raw.trim();
    }
    throw ValidationError(
      'Field "$containerName.$key" must be a non-empty string, positive integer, or null.',
    );
  }
}
