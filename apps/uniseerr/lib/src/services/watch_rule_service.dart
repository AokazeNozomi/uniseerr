import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/adult_policy.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'discover_service.dart';
import 'portal_serializers.dart';

/// Manages automated discovery watch rules with strict `AdultPolicy` gating,
/// bounded `maxPages` execution, and automatic pausing when server or user
/// adult access is revoked.
class WatchRuleService {
  WatchRuleService({
    required this.database,
    required this.discoverService,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  static const int defaultMaxPages = 3;
  static const int maximumAllowedPages = 20;

  final UniseerrDatabase database;
  final DiscoverService discoverService;
  final DateTime Function() _clock;

  /// Lists visible watch rules enforcing RBAC ownership and [AdultPolicy].
  List<Map<String, Object?>> listRules({
    required UserRecord viewer,
    required bool serverAllowAdult,
  }) {
    final allowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: viewer.allowAdult,
    );
    final rules = database.listWatchRules(
      userId: viewer.role == UserRole.admin ? null : viewer.id,
      allowAdult: allowAdult,
    );
    return rules.map(PortalSerializers.watchRule).toList(growable: false);
  }

  /// Creates a watch rule, rejecting adult rules with `403` when adult access
  /// is not effectively granted.
  Map<String, Object?> createRule({
    required UserRecord owner,
    required bool serverAllowAdult,
    required Map<String, Object?> payload,
  }) {
    final name = PortalSerializers.requireString(payload, 'name');
    final mediaType = PortalSerializers.parseMediaType(
      PortalSerializers.requireString(payload, 'mediaType'),
    );
    final providerId = PortalSerializers.requireString(
      payload,
      'providerId',
    ).toLowerCase();
    final query = PortalSerializers.requireString(payload, 'query');
    final maxPages = _parseMaxPages(payload, fallback: defaultMaxPages);
    final isAdult = _parseOptionalBool(payload, 'isAdult') ?? false;
    final enabled = _parseOptionalBool(payload, 'enabled') ?? true;

    if (!AdultPolicy.canView(
      isAdult: isAdult,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: owner.allowAdult,
    )) {
      throw const ForbiddenError(
        'Adult watch rules require adult content permission.',
        code: 'adult_policy_denied',
      );
    }

    final rule = database.createWatchRule(
      userId: owner.id,
      name: name,
      mediaType: mediaType,
      providerId: providerId,
      query: query,
      maxPages: maxPages,
      isAdult: isAdult,
      enabled: enabled,
      now: _clock(),
    );
    return PortalSerializers.watchRule(rule);
  }

  /// Updates mutable attributes of a watch rule owned by [actor] (or any rule
  /// for admins), enforcing [AdultPolicy] when enabling or marking adult.
  Map<String, Object?> updateRule({
    required UserRecord actor,
    required bool serverAllowAdult,
    required int ruleId,
    required Map<String, Object?> payload,
  }) {
    final existing = database.getWatchRuleById(ruleId);
    if (existing == null) {
      throw NotFoundError('Watch rule $ruleId was not found.');
    }
    if (actor.role != UserRole.admin && existing.userId != actor.id) {
      throw const ForbiddenError('You can only modify your own watch rules.');
    }

    final nextIsAdult =
        _parseOptionalBool(payload, 'isAdult') ?? existing.isAdult;
    final nextEnabled =
        _parseOptionalBool(payload, 'enabled') ?? existing.enabled;
    final parsedAutoPaused = _parseOptionalBool(payload, 'autoPaused');
    final nextAutoPaused =
        parsedAutoPaused ??
        (nextEnabled && existing.autoPaused ? false : existing.autoPaused);

    if (nextIsAdult || existing.isAdult) {
      final owner = database.getUserById(existing.userId);
      final actorCanView = AdultPolicy.canView(
        isAdult: true,
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: actor.allowAdult,
      );
      final ownerCanView =
          owner != null &&
          AdultPolicy.canView(
            isAdult: true,
            serverAllowAdult: serverAllowAdult,
            userAllowAdult: owner.allowAdult,
          );
      if (!actorCanView || !ownerCanView) {
        throw const ForbiddenError(
          'Adult watch rules require adult content permission.',
          code: 'adult_policy_denied',
        );
      }
    }

    final nextMaxPages = _parseMaxPages(payload, fallback: existing.maxPages);

    final updated = database.updateWatchRule(
      ruleId,
      name: payload.containsKey('name')
          ? PortalSerializers.requireString(payload, 'name')
          : null,
      query: payload.containsKey('query')
          ? PortalSerializers.requireString(payload, 'query')
          : null,
      maxPages: nextMaxPages,
      isAdult: nextIsAdult,
      enabled: nextEnabled,
      autoPaused: nextAutoPaused,
      now: _clock(),
    );
    if (updated == null) {
      throw NotFoundError('Watch rule $ruleId was not found.');
    }
    return PortalSerializers.watchRule(updated);
  }

  /// Deletes a watch rule owned by [actor] (or any rule for admins), enforcing
  /// ownership and [AdultPolicy] before deleting.
  void deleteRule({
    required UserRecord actor,
    required bool serverAllowAdult,
    required int ruleId,
  }) {
    final existing = database.getWatchRuleById(ruleId);
    if (existing == null) {
      throw NotFoundError('Watch rule $ruleId was not found.');
    }
    if (actor.role != UserRole.admin && existing.userId != actor.id) {
      throw const ForbiddenError('You can only delete your own watch rules.');
    }
    if (!AdultPolicy.canView(
      isAdult: existing.isAdult,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: actor.allowAdult,
    )) {
      throw const ForbiddenError(
        'Adult watch rules require adult content permission.',
        code: 'adult_policy_denied',
      );
    }
    final deleted = database.deleteWatchRule(
      ruleId,
      userId: actor.role == UserRole.admin ? null : actor.id,
    );
    if (!deleted) {
      throw NotFoundError('Watch rule $ruleId was not found.');
    }
  }

  /// Executes a watch rule across up to `rule.maxPages` pages, rejecting and
  /// auto-pausing adult rules if adult access has been revoked.
  Future<Map<String, Object?>> runRule({
    required UserRecord actor,
    required bool serverAllowAdult,
    required int ruleId,
  }) async {
    final rule = database.getWatchRuleById(ruleId);
    if (rule == null) {
      throw NotFoundError('Watch rule $ruleId was not found.');
    }
    if (actor.role != UserRole.admin && rule.userId != actor.id) {
      throw const ForbiddenError('You can only execute your own watch rules.');
    }
    if (rule.isAdult) {
      final owner = database.getUserById(rule.userId);
      final ownerCanView =
          owner != null &&
          AdultPolicy.canView(
            isAdult: true,
            serverAllowAdult: serverAllowAdult,
            userAllowAdult: owner.allowAdult,
          );
      final actorCanView = AdultPolicy.canView(
        isAdult: true,
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: actor.allowAdult,
      );
      if (!ownerCanView || !actorCanView) {
        if (!ownerCanView) {
          database.pauseAdultRulesForUser(rule.userId, now: _clock());
        }
        throw const ForbiddenError(
          'Adult watch rule was paused because adult access is disabled.',
          code: 'adult_policy_denied',
        );
      }
    }

    if (!rule.enabled || rule.autoPaused) {
      throw const ConflictError(
        'Watch rule is disabled or paused and cannot be executed.',
      );
    }

    final expectedProvider = rule.providerId.toLowerCase();
    final matches = <Map<String, Object?>>[];
    var pagesScanned = 0;
    for (var page = 1; page <= rule.maxPages; page++) {
      pagesScanned += 1;
      final result = await discoverService.search(
        query: rule.query,
        mediaTypeFilter: rule.mediaType.wireValue,
        providerId: expectedProvider,
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: rule.isAdult && actor.allowAdult,
        page: page,
      );
      final pageItems = result['items'];
      if (pageItems is List && pageItems.isNotEmpty) {
        for (final entry in pageItems) {
          if (entry is Map<String, Object?> &&
              (entry['providerId'] as String?)?.toLowerCase() ==
                  expectedProvider) {
            matches.add(entry);
          }
        }
      } else {
        break;
      }
    }

    database.touchWatchRuleChecked(ruleId, _clock());

    return <String, Object?>{
      'ruleId': '$ruleId',
      'pagesScanned': pagesScanned,
      'matches': matches,
    };
  }

  /// Pauses all enabled adult watch rules globally.
  int pauseAllAdultRules() => database.pauseAllAdultRules(now: _clock());

  static int _parseMaxPages(
    Map<String, Object?> payload, {
    required int fallback,
  }) {
    if (!payload.containsKey('maxPages')) {
      return fallback;
    }
    final raw = payload['maxPages'];
    if (raw is! int || raw < 1 || raw > maximumAllowedPages) {
      throw const ValidationError(
        'Field "maxPages" must be an integer between 1 and $maximumAllowedPages.',
      );
    }
    return raw;
  }

  static bool? _parseOptionalBool(Map<String, Object?> payload, String key) {
    if (!payload.containsKey(key)) {
      return null;
    }
    final raw = payload[key];
    if (raw is! bool) {
      throw ValidationError('Field "$key" must be a boolean.');
    }
    return raw;
  }
}
