import 'package:logging/logging.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/notification_client.dart';
import '../config/uniseerr_config.dart';
import '../domain/adult_policy.dart';
import '../domain/media_identity.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'discover_service.dart';
import 'portal_serializers.dart';
import 'request_service.dart';

/// Manages automated discovery watch rules with strict `AdultPolicy` gating,
/// bounded `maxPages` execution, Option A opt-in `autoRequest`, first-run
/// baseline seeding, and automatic pausing when adult access is revoked.
class WatchRuleService {
  WatchRuleService({
    required this.database,
    required this.discoverService,
    this.config,
    this.requestService,
    SecretRedactor? redactor,
    Logger? logger,
    DateTime Function()? clock,
  }) : redactor = redactor ?? SecretRedactor(),
       _logger = logger ?? Logger('uniseerr.watch_rules'),
       _clock = clock ?? DateTime.now;

  static const int defaultMaxPages = 3;
  static const int maximumAllowedPages = 20;

  final UniseerrDatabase database;
  final DiscoverService discoverService;
  final UniseerrConfig? config;
  final RequestService? requestService;
  final SecretRedactor redactor;
  final Logger _logger;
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
    final autoRequest = _parseOptionalBool(payload, 'autoRequest') ?? false;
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
      autoRequest: autoRequest,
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
    final nextAutoRequest =
        _parseOptionalBool(payload, 'autoRequest') ?? existing.autoRequest;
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
    final nextQuery = payload.containsKey('query')
        ? PortalSerializers.requireString(payload, 'query')
        : null;
    final resetLastChecked =
        (nextQuery != null && nextQuery != existing.query) ||
        nextIsAdult != existing.isAdult ||
        nextMaxPages > existing.maxPages;

    final updated = database.updateWatchRule(
      ruleId,
      name: payload.containsKey('name')
          ? PortalSerializers.requireString(payload, 'name')
          : null,
      query: nextQuery,
      maxPages: nextMaxPages,
      isAdult: nextIsAdult,
      autoRequest: nextAutoRequest,
      enabled: nextEnabled,
      autoPaused: nextAutoPaused,
      resetLastChecked: resetLastChecked,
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

    final domainEnabledBefore = PortalSerializers.readEnabledDomains(database)
        .contains(rule.mediaType);
    final expectedProvider = rule.providerId.toLowerCase();
    final matches = <Map<String, Object?>>[];
    var pagesScanned = 0;
    var hadUpstreamError = false;
    for (var page = 1; page <= rule.maxPages; page++) {
      pagesScanned += 1;
      final outcome = await discoverService.searchWithStatus(
        query: rule.query,
        mediaTypeFilter: rule.mediaType.wireValue,
        providerId: expectedProvider,
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: rule.isAdult && actor.allowAdult,
        page: page,
      );
      if (outcome.hasUpstreamError) {
        hadUpstreamError = true;
      }
      final pageItems = outcome.response['items'];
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

    // Re-read rule, users, and policy after async searches (prevents TOCTOU
    // FK errors, stale writes, and post-revocation adult leaks).
    final postSearchRule = database.getWatchRuleById(ruleId);
    if (postSearchRule == null) {
      throw NotFoundError('Watch rule $ruleId was not found.');
    }
    final currentActor = database.getUserById(actor.id);
    final owner = postSearchRule.userId == actor.id
        ? currentActor
        : database.getUserById(postSearchRule.userId);
    if (currentActor == null ||
        !currentActor.isActive ||
        owner == null ||
        !owner.isActive) {
      throw const ForbiddenError('Account is inactive.');
    }
    if (currentActor.role != UserRole.admin &&
        postSearchRule.userId != currentActor.id) {
      throw const ForbiddenError('You can only execute your own watch rules.');
    }
    final postServerAllowAdult =
        serverAllowAdult && _readServerAllowAdult(fallback: serverAllowAdult);
    if (postSearchRule.isAdult) {
      final ownerCanView = AdultPolicy.canView(
        isAdult: true,
        serverAllowAdult: postServerAllowAdult,
        userAllowAdult: owner.allowAdult,
      );
      final actorCanView = AdultPolicy.canView(
        isAdult: true,
        serverAllowAdult: postServerAllowAdult,
        userAllowAdult: currentActor.allowAdult,
      );
      if (!ownerCanView || !actorCanView) {
        if (!ownerCanView) {
          database.pauseAdultRulesForUser(postSearchRule.userId, now: _clock());
        }
        throw const ForbiddenError(
          'Adult watch rule was paused because adult access is disabled.',
          code: 'adult_policy_denied',
        );
      }
    }
    if (!postSearchRule.enabled ||
        postSearchRule.autoPaused ||
        _searchParametersChanged(rule, postSearchRule)) {
      throw const ConflictError(
        'Watch rule changed or was disabled while executing.',
      );
    }

    final domainEnabledAfter = PortalSerializers.readEnabledDomains(database)
        .contains(postSearchRule.mediaType);
    if (domainEnabledBefore &&
        domainEnabledAfter &&
        !(postSearchRule.lastCheckedAt == null && hadUpstreamError)) {
      if (postSearchRule.lastCheckedAt == null) {
        database.recordNewWatchRuleMatches(
          ruleId,
          _extractMatchCandidates(matches, postSearchRule.mediaType),
          now: _clock(),
        );
      }
      database.touchWatchRuleChecked(ruleId, _clock());
    }

    return <String, Object?>{
      'ruleId': '$ruleId',
      'pagesScanned': pagesScanned,
      'matches': matches,
    };
  }

  bool _readServerAllowAdult({bool? fallback}) {
    final stored = database.getSetting('allowAdultContent');
    if (stored != null) {
      return stored.trim().toLowerCase() == 'true';
    }
    if (fallback != null) {
      return fallback;
    }
    return config?.allowAdultContent ?? false;
  }

  /// Evaluates all enabled, non-paused watch rules on a schedule with Option A
  /// semantics: baseline-seeds on first run (`lastCheckedAt == null`), notifies
  /// once per new match when `autoRequest == false`, and submits quota/policy-
  /// safe requests when `autoRequest == true`.
  Future<Map<String, Object?>> runScheduledRules() async {
    final rules = database.listScheduledCandidateRules();
    var evaluated = 0;
    var notificationsSent = 0;
    var requestsSubmitted = 0;
    var paused = 0;
    var errors = 0;

    for (final rule in rules) {
      try {
        var serverAllowAdult = _readServerAllowAdult();
        var owner = database.getUserById(rule.userId);
        if (owner == null || !owner.isActive) {
          continue;
        }
        if (rule.isAdult &&
            !AdultPolicy.canView(
              isAdult: true,
              serverAllowAdult: serverAllowAdult,
              userAllowAdult: owner.allowAdult,
            )) {
          paused += database.pauseAdultRulesForUser(rule.userId, now: _clock());
          continue;
        }

        if (!PortalSerializers.readEnabledDomains(database)
            .contains(rule.mediaType)) {
          continue;
        }

        evaluated += 1;
        final expectedProvider = rule.providerId.toLowerCase();
        final matches = <Map<String, Object?>>[];
        var hadUpstreamError = false;
        for (var page = 1; page <= rule.maxPages; page++) {
          final outcome = await discoverService.searchWithStatus(
            query: rule.query,
            mediaTypeFilter: rule.mediaType.wireValue,
            providerId: expectedProvider,
            serverAllowAdult: serverAllowAdult,
            userAllowAdult: rule.isAdult && owner.allowAdult,
            page: page,
          );
          if (outcome.hasUpstreamError) {
            hadUpstreamError = true;
          }
          final pageItems = outcome.response['items'];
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

        // Re-read rule, server policy, and owner after async searches (prevents TOCTOU leaks).
        serverAllowAdult = _readServerAllowAdult();
        owner = database.getUserById(rule.userId);
        final postSearchRule = database.getWatchRuleById(rule.id);
        if (owner == null ||
            !owner.isActive ||
            postSearchRule == null ||
            !postSearchRule.enabled ||
            postSearchRule.autoPaused) {
          continue;
        }
        if (postSearchRule.isAdult &&
            !AdultPolicy.canView(
              isAdult: true,
              serverAllowAdult: serverAllowAdult,
              userAllowAdult: owner.allowAdult,
            )) {
          paused += database.pauseAdultRulesForUser(
            postSearchRule.userId,
            now: _clock(),
          );
          continue;
        }
        if (_searchParametersChanged(rule, postSearchRule)) {
          continue;
        }
        if (!PortalSerializers.readEnabledDomains(database)
            .contains(postSearchRule.mediaType)) {
          continue;
        }

        final now = _clock();
        final isBaselineRun = postSearchRule.lastCheckedAt == null;
        if (isBaselineRun && hadUpstreamError) {
          continue;
        }
        final candidates = _extractMatchCandidates(
          matches,
          postSearchRule.mediaType,
        );

        if (isBaselineRun || !postSearchRule.autoRequest) {
          final newMatches = database.recordNewWatchRuleMatches(
            postSearchRule.id,
            candidates,
            now: now,
          );
          database.touchWatchRuleChecked(postSearchRule.id, now);
          if (isBaselineRun || newMatches.isEmpty) {
            continue;
          }
          final anyAdult =
              postSearchRule.isAdult || newMatches.any((item) => item.isAdult);
          if (anyAdult &&
              !AdultPolicy.canView(
                isAdult: true,
                serverAllowAdult: serverAllowAdult,
                userAllowAdult: owner.allowAdult,
              )) {
            continue;
          }
          final topTitles = newMatches
              .take(5)
              .map((item) => item.title)
              .join(', ');
          if (requestService != null) {
            await requestService!.sendNotification(
              NotificationEvent(
                eventType: 'watch_rule_matches',
                title:
                    'Watch rule "${postSearchRule.name}": ${newMatches.length} new match(es)',
                message: topTitles,
                isAdult: anyAdult,
                mediaType: postSearchRule.mediaType,
                timestamp: _clock(),
              ),
            );
            notificationsSent += 1;
          }
          continue;
        }

        final newMatches = database.filterUnseenWatchRuleMatches(
          postSearchRule.id,
          candidates,
        );
        database.touchWatchRuleChecked(postSearchRule.id, now);
        if (newMatches.isEmpty || requestService == null) {
          continue;
        }

        for (final match in newMatches) {
          // Re-read rule, owner, and server policy per iteration so mid-loop
          // revocations/deactivations/disables stop immediately.
          serverAllowAdult = _readServerAllowAdult();
          owner = database.getUserById(rule.userId);
          final latestRule = database.getWatchRuleById(rule.id);
          if (owner == null ||
              !owner.isActive ||
              latestRule == null ||
              !latestRule.enabled ||
              latestRule.autoPaused ||
              !latestRule.autoRequest) {
            break;
          }
          if (latestRule.isAdult &&
              !AdultPolicy.canView(
                isAdult: true,
                serverAllowAdult: serverAllowAdult,
                userAllowAdult: owner.allowAdult,
              )) {
            paused += database.pauseAdultRulesForUser(
              rule.userId,
              now: _clock(),
            );
            break;
          }
          if (_searchParametersChanged(rule, latestRule)) {
            break;
          }

          final mediaId = CanonicalMediaId(
            mediaType: match.mediaType,
            providerId: match.providerId,
            externalId: match.externalId,
          );
          if (database.getLibraryItem(mediaId) != null ||
              database.findActiveRequestForMedia(mediaId, allowAdult: true) !=
                  null) {
            database.recordNewWatchRuleMatches(
              rule.id,
              <WatchRuleMatchCandidate>[match],
              now: _clock(),
            );
            continue;
          }
          final rawCover = match.coverUrl;
          final safeCover =
              rawCover != null && rawCover.startsWith('/api/v1/covers/')
              ? rawCover
              : null;
          try {
            await requestService!.createRequest(
              requester: owner,
              serverAllowAdult: serverAllowAdult,
              payload: <String, Object?>{
                'mediaType': match.mediaType.wireValue,
                'providerId': match.providerId,
                'externalId': match.externalId,
                'title': match.title,
                'isAdult': latestRule.isAdult || match.isAdult,
                'coverUrl': ?safeCover,
                'note': 'Auto-requested by watch rule "${latestRule.name}".',
              },
            );
            requestsSubmitted += 1;
            database.recordNewWatchRuleMatches(
              rule.id,
              <WatchRuleMatchCandidate>[match],
              now: _clock(),
            );
          } on RateLimitError catch (error) {
            _logger.info(
              'Stopping auto-request for watch rule=${rule.id} due to quota: '
              '${redactor.redactString(error.message)}',
            );
            break;
          } on ConflictError {
            database.recordNewWatchRuleMatches(
              rule.id,
              <WatchRuleMatchCandidate>[match],
              now: _clock(),
            );
          } on ForbiddenError catch (error) {
            if (error.code == 'domain_disabled' ||
                (latestRule.isAdult && error.code == 'adult_policy_denied')) {
              if (latestRule.isAdult && error.code == 'adult_policy_denied') {
                paused += database.pauseAdultRulesForUser(
                  rule.userId,
                  now: _clock(),
                );
              }
              break;
            }
            database.recordNewWatchRuleMatches(
              rule.id,
              <WatchRuleMatchCandidate>[match],
              now: _clock(),
            );
          }
          if (database.getWatchRuleById(rule.id) == null) {
            break;
          }
        }
      } on Object catch (error) {
        errors += 1;
        _logger.warning(
          'Scheduled watch rule=${rule.id} failed: '
          '${redactor.redactString(error.toString())}',
        );
      }
    }

    return <String, Object?>{
      'evaluated': evaluated,
      'notificationsSent': notificationsSent,
      'requestsSubmitted': requestsSubmitted,
      'paused': paused,
      'errors': errors,
    };
  }

  /// Pauses all enabled adult watch rules globally.
  int pauseAllAdultRules() => database.pauseAllAdultRules(now: _clock());

  static List<WatchRuleMatchCandidate> _extractMatchCandidates(
    List<Map<String, Object?>> matches,
    MediaType fallbackMediaType,
  ) {
    final candidates = <WatchRuleMatchCandidate>[];
    for (final entry in matches) {
      final rawExternalId = entry['externalId'];
      final rawProviderId = entry['providerId'];
      if (rawExternalId is! String ||
          rawExternalId.trim().isEmpty ||
          rawProviderId is! String ||
          rawProviderId.trim().isEmpty) {
        continue;
      }
      final rawMediaType = entry['mediaType'];
      final mediaType = rawMediaType is String
          ? (MediaType.tryParse(rawMediaType) ?? fallbackMediaType)
          : fallbackMediaType;
      final rawTitle = entry['title'];
      final title = rawTitle is String && rawTitle.trim().isNotEmpty
          ? rawTitle.trim()
          : rawExternalId.trim();
      final coverUrl = entry['coverUrl'] is String
          ? entry['coverUrl'] as String
          : null;
      candidates.add(
        WatchRuleMatchCandidate(
          mediaType: mediaType,
          providerId: rawProviderId.trim().toLowerCase(),
          externalId: rawExternalId.trim(),
          title: title,
          isAdult: entry['isAdult'] == true,
          coverUrl: coverUrl,
        ),
      );
    }
    return candidates;
  }

  static bool _searchParametersChanged(
    WatchRuleRecord initial,
    WatchRuleRecord latest,
  ) =>
      latest.isAdult != initial.isAdult ||
      latest.query != initial.query ||
      latest.maxPages != initial.maxPages ||
      latest.providerId != initial.providerId ||
      latest.mediaType != initial.mediaType;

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
