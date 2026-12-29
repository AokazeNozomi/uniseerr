import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/arr_v3_client.dart';
import '../clients/notification_client.dart';
import '../clients/radarr_client.dart';
import '../clients/scryer_client.dart';
import '../clients/sonarr_client.dart';
import '../config/uniseerr_config.dart';
import '../domain/adult_policy.dart';
import '../domain/media_identity.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'blocklist_service.dart';
import 'cover_store.dart';
import 'integration_service.dart';
import 'override_rule_service.dart';
import 'portal_serializers.dart';

/// Handles media request creation, `AdultPolicy` gating, rolling quota
/// enforcement, approval/decline/cancellation, dispatch to Radarr, Sonarr,
/// Whisparr, Scryer, Inkarr, and Phonarr, Fulfillment status polling, and
/// adult-isolated notifications.
class RequestService {
  RequestService({
    required this.database,
    required this.config,
    required this.integrationService,
    required this.coverStore,
    this.overrideRuleService,
    this.blocklistService,
    this.httpClient,
    this.notificationHttpClient,
    SecretRedactor? redactor,
    Logger? logger,
    DateTime Function()? clock,
  }) : redactor = redactor ?? SecretRedactor(),
       _logger = logger ?? Logger('uniseerr.requests'),
       _clock = clock ?? DateTime.now;

  final UniseerrDatabase database;
  final UniseerrConfig config;
  final IntegrationService integrationService;
  final CoverStore coverStore;
  final OverrideRuleService? overrideRuleService;
  final BlocklistService? blocklistService;
  final http.Client? httpClient;
  final http.Client? notificationHttpClient;
  final SecretRedactor redactor;
  final Logger _logger;
  final DateTime Function() _clock;

  /// Lists visible media requests enforcing [AdultPolicy] and RBAC ownership.
  List<Map<String, Object?>> listRequests({
    required UserRecord viewer,
    required bool serverAllowAdult,
    RequestStatus? status,
  }) {
    final effectiveAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: viewer.allowAdult,
    );
    final rows = database.listMediaRequests(
      allowAdult: effectiveAdult,
      requestedByUserId: viewer.role == UserRole.admin ? null : viewer.id,
      status: status,
    );
    final visible = <Map<String, Object?>>[];
    for (final record in rows) {
      final effectiveIsAdult = _resolveRequestAdult(record);
      var current = record;
      if (effectiveIsAdult && !record.isAdult) {
        database.ratchetRequestAdult(record.id, now: _clock());
        coverStore.ratchetCanonicalMediaAdult(record.mediaId);
        current = database.getMediaRequestById(record.id) ?? record;
      }
      if (!AdultPolicy.canView(
        isAdult: effectiveIsAdult,
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: viewer.allowAdult,
      )) {
        continue;
      }
      final serialized = _serializeRequest(
        current,
        includeAdminFields: viewer.role == UserRole.admin,
      );
      serialized['isAdult'] = effectiveIsAdult;
      visible.add(serialized);
    }
    return visible;
  }

  static const Set<String> _reservedOptionKeys = <String>{
    'coverUrl',
    'targetInstanceId',
    'note',
    'releaseId',
    'releaseTitle',
    'sourceUrl',
    'canonicalUrl',
    'translate',
    'translateOnly',
    'targetRemoteRequestId',
    'is4k',
    'rootFolderPath',
    'qualityProfileId',
    'libraryId',
    'tags',
    'externalIds',
    'seasons',
    'monitorType',
  };

  static const Set<String> _allowedMonitorTypes = <String>{
    'all',
    'future',
    'missing_and_future',
    'specific_seasons',
  };

  static const Set<String> _allowedExternalIdKeys = <String>{
    'tvdbId',
    'tmdbId',
    'imdbId',
    'anilistId',
  };

  static const Set<String> _adminRoutingOptionKeys = <String>{
    'targetInstanceId',
    'rootFolderPath',
    'qualityProfileId',
    'libraryId',
    'tags',
  };

  static const Set<String> _fulfillmentOptionAllowlist = <String>{
    'sourceLanguage',
    'targetLanguage',
    'lrcMode',
  };

  static const Set<String> _allowedLrcModes = <String>{'en-only', 'bilingual'};

  /// Returns enabled acquisition instances supporting [mediaType] and matching
  /// [isAdult] without exposing sensitive configuration to non-admins.
  Map<String, Object?> getRequestOptions({
    required UserRecord viewer,
    required bool serverAllowAdult,
    required MediaType mediaType,
    required bool isAdult,
  }) {
    if (!AdultPolicy.canView(
      isAdult: isAdult,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: viewer.allowAdult,
    )) {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }
    final isAdmin = viewer.role == UserRole.admin;
    final matching = database
        .listInstances(enabled: true)
        .where((instance) {
          if (instance.kind == ServiceInstanceKind.jellyfin ||
              instance.kind == ServiceInstanceKind.komga ||
              instance.kind == ServiceInstanceKind.shoko) {
            return false;
          }
          if (!instance.mediaTypes.contains(mediaType)) {
            return false;
          }
          return instance.isAdult == isAdult;
        })
        .toList(growable: false);
    final has4k = matching.any((instance) => instance.extra['is4k'] == true);
    final items = matching
        .map((instance) {
          final defaultTags = _extractStringList(instance.extra['defaultTags']);
          final scryerQualityProfileId =
              instance.extra['defaultScryerQualityProfileId'];
          final scryerLibraryId = instance.extra['defaultScryerLibraryId'];
          return <String, Object?>{
            'id': instance.id,
            'name': instance.name,
            'kind': instance.kind.wireValue,
            'isDefault': instance.extra['isDefault'] == true,
            'is4k': instance.extra['is4k'] == true,
            'isAdult': instance.isAdult,
            if (isAdmin) ...<String, Object?>{
              if (instance.defaultRootFolder != null)
                'defaultRootFolder': instance.defaultRootFolder,
              if (instance.defaultQualityProfileId != null)
                'defaultQualityProfileId': instance.defaultQualityProfileId,
              if (scryerQualityProfileId is String &&
                  scryerQualityProfileId.isNotEmpty)
                'defaultScryerQualityProfileId': scryerQualityProfileId,
              if (scryerLibraryId is String && scryerLibraryId.isNotEmpty)
                'defaultScryerLibraryId': scryerLibraryId,
              if (defaultTags.isNotEmpty) 'defaultTags': defaultTags,
            },
          };
        })
        .toList(growable: false);
    return <String, Object?>{'has4k': has4k, 'items': items};
  }

  /// Creates a new media request enforcing `AdultPolicy`, rolling user quota,
  /// and auto-approval dispatch rules.
  Future<Map<String, Object?>> createRequest({
    required UserRecord requester,
    required bool serverAllowAdult,
    required Map<String, Object?> payload,
  }) async {
    final mediaType = PortalSerializers.parseMediaType(
      PortalSerializers.requireString(payload, 'mediaType'),
    );
    final providerId = PortalSerializers.requireString(
      payload,
      'providerId',
    ).toLowerCase();
    final externalId = PortalSerializers.requireString(payload, 'externalId');
    final title = PortalSerializers.requireString(payload, 'title');
    final rawIsAdult = payload['isAdult'];
    if (rawIsAdult is! bool) {
      throw const ValidationError(
        'Field "isAdult" must be explicitly supplied as a boolean.',
      );
    }

    final coverUrl = PortalSerializers.optionalString(payload, 'coverUrl');
    _validateCoverUrl(coverUrl);
    final sourceUrl = _parseSourceUrl(payload);
    final rawTranslate = payload['translate'];
    if (rawTranslate != null && rawTranslate is! bool) {
      throw const ValidationError('Field "translate" must be a boolean.');
    }
    final translate = rawTranslate == true;
    final rawIs4k = payload['is4k'];
    if (rawIs4k != null && rawIs4k is! bool) {
      throw const ValidationError('Field "is4k" must be a boolean.');
    }
    final is4k = rawIs4k == true;

    final hasAdminRoutingOverride = _adminRoutingOptionKeys.any(
      (key) => payload.containsKey(key) && payload[key] != null,
    );
    if (hasAdminRoutingOverride && requester.role != UserRole.admin) {
      throw const ForbiddenError(
        'Only administrators can specify custom routing options.',
      );
    }

    final requestedByUserId = _parseOptionalRequestedByUserId(payload);
    if (requestedByUserId != null && requester.role != UserRole.admin) {
      throw const ForbiddenError(
        'Only administrators can create requests on behalf of another user.',
      );
    }
    UserRecord effectiveRequester = requester;
    if (requestedByUserId != null) {
      final targetUser = database.getUserById(requestedByUserId);
      if (targetUser == null) {
        throw NotFoundError('Target user $requestedByUserId was not found.');
      }
      if (!targetUser.isActive) {
        throw ValidationError(
          'Target user "${targetUser.username}" is disabled.',
        );
      }
      effectiveRequester = targetUser;
    }

    final rootFolderPath = _parseOptionalNonBlankString(
      payload,
      'rootFolderPath',
    );
    final qualityProfileId = _parseOptionalQualityProfileId(
      payload,
      'qualityProfileId',
    );
    final libraryId = _parseOptionalNonBlankString(payload, 'libraryId');
    final requestTags = _parseOptionalTags(payload, 'tags');
    final genres = _parseOptionalTags(payload, 'genres');
    final languages = _parseOptionalTags(payload, 'languages');
    final externalIds = _parseOptionalExternalIds(payload);
    final seasons = _parseOptionalSeasons(payload);
    final monitorType = _parseOptionalMonitorType(payload);

    final mediaId = CanonicalMediaId(
      mediaType: mediaType,
      providerId: providerId,
      externalId: externalId,
    );

    final requestedInstanceId = _parseOptionalNonBlankString(
      payload,
      'targetInstanceId',
    );
    ServiceInstanceRecord? targetInstance;
    if (requestedInstanceId != null) {
      targetInstance = database.getInstanceById(requestedInstanceId);
      if (targetInstance == null || !targetInstance.enabled) {
        throw NotFoundError(
          'Service instance "$requestedInstanceId" was not found or is disabled.',
        );
      }
    }

    final isAdult =
        rawIsAdult ||
        (database.getLibraryItem(mediaId)?.isAdult ?? false) ||
        database.hasAdultRequestForMedia(mediaId) ||
        coverStore.isCanonicalMediaAdult(mediaId) ||
        coverStore.isCoverUrlAdult(coverUrl) ||
        (targetInstance?.isAdult ?? false);

    if (!AdultPolicy.canView(
      isAdult: isAdult,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: requester.allowAdult,
    )) {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }
    if (effectiveRequester.id != requester.id &&
        !AdultPolicy.canView(
          isAdult: isAdult,
          serverAllowAdult: serverAllowAdult,
          userAllowAdult: effectiveRequester.allowAdult,
        )) {
      throw const ForbiddenError(
        'Adult content is disabled for the target user.',
        code: 'adult_policy_denied',
      );
    }

    final enabledDomains = PortalSerializers.readEnabledDomains(database);
    if (!enabledDomains.contains(mediaType)) {
      throw ForbiddenError(
        'Media domain "${mediaType.wireValue}" is currently disabled.',
        code: 'domain_disabled',
      );
    }

    if (blocklistService?.isBlocklisted(mediaId) == true) {
      throw const ForbiddenError(
        'This title is blocklisted and cannot be requested.',
        code: 'title_blocklisted',
      );
    }

    if (targetInstance != null) {
      _validateTargetInstance(targetInstance, mediaType);
    }

    var effectiveTargetInstanceId = requestedInstanceId;
    var effectiveRootFolderPath = rootFolderPath;
    var effectiveQualityProfileId = qualityProfileId;
    var effectiveTags = requestTags;
    var effectiveTranslate = translate;
    var effectiveIsAdult = isAdult;

    final requesterAllowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: requester.allowAdult,
    );
    final effectiveRequesterAllowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: effectiveRequester.allowAdult,
    );
    final matchedRule = overrideRuleService?.evaluateFirstMatch(
      mediaType: mediaType,
      providerId: providerId,
      genres: genres,
      languages: languages,
      userId: effectiveRequester.id,
      isAdult: effectiveIsAdult,
      is4k: is4k,
      allowAdult: requesterAllowAdult && effectiveRequesterAllowAdult,
    );
    if (matchedRule != null) {
      if (effectiveTargetInstanceId == null &&
          matchedRule.targetInstanceId != null) {
        final ruleInstance = database.getInstanceById(
          matchedRule.targetInstanceId!,
        );
        if (ruleInstance == null || !ruleInstance.enabled) {
          throw NotFoundError(
            'Service instance "${matchedRule.targetInstanceId}" was not found or is disabled.',
          );
        }
        if (ruleInstance.isAdult &&
            (!requesterAllowAdult || !effectiveRequesterAllowAdult)) {
          throw const ForbiddenError(
            'Adult content is disabled for this account.',
            code: 'adult_policy_denied',
          );
        }
        _validateTargetInstance(ruleInstance, mediaType);
        effectiveTargetInstanceId = ruleInstance.id;
        if (ruleInstance.isAdult) {
          effectiveIsAdult = true;
        }
      }
      if (effectiveRootFolderPath == null &&
          matchedRule.rootFolderPath != null) {
        effectiveRootFolderPath = matchedRule.rootFolderPath;
      }
      if (effectiveQualityProfileId == null &&
          matchedRule.qualityProfileId != null) {
        effectiveQualityProfileId = matchedRule.qualityProfileId;
      }
      if (effectiveTags.isEmpty && matchedRule.tags.isNotEmpty) {
        effectiveTags = matchedRule.tags;
      }
      if (rawTranslate == null && matchedRule.translate != null) {
        effectiveTranslate = matchedRule.translate!;
      }
    }

    final sanitizedOptions = <String, Object?>{
      if (payload['options'] is Map)
        for (final entry in (payload['options'] as Map).entries)
          if (entry.key is String && !_reservedOptionKeys.contains(entry.key))
            entry.key as String: entry.value,
    };
    _validateTranslationOptions(sanitizedOptions);
    final note = PortalSerializers.optionalString(payload, 'note');
    final options = <String, Object?>{
      ...sanitizedOptions,
      'coverUrl': ?coverUrl,
      'note': ?note,
      'targetInstanceId': ?effectiveTargetInstanceId,
      'sourceUrl': ?sourceUrl,
      'translate': effectiveTranslate,
      'is4k': is4k,
      'rootFolderPath': ?effectiveRootFolderPath,
      'qualityProfileId': ?effectiveQualityProfileId,
      'libraryId': ?libraryId,
      if (effectiveTags.isNotEmpty) 'tags': effectiveTags,
      if (externalIds.isNotEmpty) 'externalIds': externalIds,
      'seasons': ?seasons,
      'monitorType': ?monitorType,
    };

    final shouldAutoApprove =
        requester.role == UserRole.admin || effectiveRequester.autoApprove;
    final initialStatus = shouldAutoApprove
        ? RequestStatus.approved
        : RequestStatus.pending;
    final now = _clock();
    final effectiveQuota =
        effectiveRequester.quotaLimit ??
        PortalSerializers.readDefaultQuota(database);
    final windowStart = now.toUtc().subtract(
      Duration(days: effectiveRequester.quotaWindowDays),
    );

    var record = database.createMediaRequestWithQuota(
      mediaId: mediaId,
      title: title,
      isAdult: effectiveIsAdult,
      allowAdult: effectiveRequesterAllowAdult,
      requestedByUserId: effectiveRequester.id,
      enforceQuota: requester.role != UserRole.admin,
      quotaLimit: effectiveQuota,
      quotaWindowStartUtc: windowStart,
      status: initialStatus,
      fulfillmentInstanceId: effectiveTargetInstanceId,
      stage: shouldAutoApprove ? 'approved' : 'pending_approval',
      options: options,
      now: now,
    );
    if (record.isAdult) {
      database.ratchetLibraryItemAdult(mediaId, now: now);
    }

    if (shouldAutoApprove) {
      record = await _dispatchRequest(
        record,
        requesterUsername: effectiveRequester.username,
        requestedInstanceId: effectiveTargetInstanceId,
      );
    }

    if (shouldAutoApprove && record.status == RequestStatus.failed) {
      await sendNotification(
        NotificationEvent(
          eventType: 'request_failed',
          title: 'Request failed: ${record.title}',
          message:
              record.error ??
              'Failed to dispatch request by ${effectiveRequester.username}.',
          isAdult: record.isAdult,
          mediaType: record.mediaType,
          timestamp: _clock(),
        ),
      );
    } else if (shouldAutoApprove && record.status == RequestStatus.approved) {
      await sendNotification(
        NotificationEvent(
          eventType: 'request_approved',
          title: 'Request approved: ${record.title}',
          message:
              'Approved for ${effectiveRequester.username} (${mediaType.wireValue}); awaiting fulfillment instance.',
          isAdult: record.isAdult,
          mediaType: record.mediaType,
          timestamp: _clock(),
        ),
      );
    } else {
      await sendNotification(
        NotificationEvent(
          eventType: shouldAutoApprove ? 'request_approved' : 'request_pending',
          title: shouldAutoApprove
              ? 'Request submitted: ${record.title}'
              : 'New request pending approval: ${record.title}',
          message:
              'Requested by ${effectiveRequester.username} (${mediaType.wireValue}).',
          isAdult: record.isAdult,
          mediaType: record.mediaType,
          timestamp: _clock(),
        ),
      );
    }

    return _serializeRequest(
      record,
      includeAdminFields: requester.role == UserRole.admin,
    );
  }

  /// Requests KeigoSub translation for an existing media request.
  ///
  /// Allowed for admins, `autoApprove` users, or the original requester.
  Future<Map<String, Object?>> requestTranslationForExisting({
    required UserRecord actor,
    required bool serverAllowAdult,
    required int requestId,
  }) async {
    final existing = database.getMediaRequestById(requestId);
    if (existing == null) {
      throw NotFoundError('Media request $requestId was not found.');
    }
    final isAllowed =
        actor.role == UserRole.admin ||
        actor.autoApprove ||
        existing.requestedByUserId == actor.id;
    if (!isAllowed) {
      throw const ForbiddenError(
        'You do not have permission to request translation for this item.',
      );
    }
    final ratcheted = _enforceRequestAdultPolicy(
      existing,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: actor.allowAdult,
    );
    if (ratcheted.status == RequestStatus.cancelled ||
        ratcheted.status == RequestStatus.denied ||
        ratcheted.status == RequestStatus.failed) {
      throw ConflictError(
        'Cannot request translation for a ${PortalSerializers.requestStatusForClient(ratcheted.status)} request.',
      );
    }
    if (ratcheted.options['translate'] == true) {
      return _serializeRequest(
        ratcheted,
        includeAdminFields: actor.role == UserRole.admin,
      );
    }
    if (ratcheted.stage == 'dispatching') {
      throw ConflictError(
        'Cannot request translation while request ${ratcheted.id} is being dispatched.',
      );
    }
    if (ratcheted.status == RequestStatus.pending ||
        (ratcheted.status == RequestStatus.approved &&
            ratcheted.fulfillmentInstanceId == null)) {
      final updated = database.transitionIfAccepted(
        ratcheted.id,
        predicate: (current) =>
            (current.status == RequestStatus.pending ||
                (current.status == RequestStatus.approved &&
                    current.fulfillmentInstanceId == null)) &&
            current.stage != 'dispatching',
        optionsTransform: (current) => <String, Object?>{
          ...current.options,
          'translate': true,
        },
        now: _clock(),
      );
      if (updated == null) {
        final latest = database.getMediaRequestById(ratcheted.id);
        if (latest != null && latest.options['translate'] == true) {
          return _serializeRequest(
            latest,
            includeAdminFields: actor.role == UserRole.admin,
          );
        }
        throw ConflictError(
          'Request ${ratcheted.id} changed state before translation could be queued.',
        );
      }
      return _serializeRequest(
        updated,
        includeAdminFields: actor.role == UserRole.admin,
      );
    }

    final instance = _selectDispatchInstance(
      ratcheted,
      requestedInstanceId: ratcheted.fulfillmentInstanceId,
    );
    if (instance == null) {
      throw const ValidationError(
        'No enabled matching service instance is configured.',
      );
    }
    if (!AdultPolicy.canView(
      isAdult: ratcheted.isAdult || instance.isAdult,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: actor.allowAdult,
    )) {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }
    final claimed = database.transitionIfAccepted(
      ratcheted.id,
      predicate: (current) =>
          !const <RequestStatus>{
            RequestStatus.cancelled,
            RequestStatus.denied,
            RequestStatus.failed,
          }.contains(current.status) &&
          current.stage != 'dispatching' &&
          current.options['translate'] != true &&
          current.options['_translationDispatching'] != true,
      ratchetAdult: instance.isAdult,
      optionsTransform: (current) => <String, Object?>{
        ...current.options,
        '_translationDispatching': true,
      },
      now: _clock(),
    );
    if (claimed == null) {
      final latest = database.getMediaRequestById(ratcheted.id);
      if (latest != null && latest.options['translate'] == true) {
        return _serializeRequest(
          latest,
          includeAdminFields: actor.role == UserRole.admin,
        );
      }
      throw ConflictError(
        'Translation is already being dispatched or request ${ratcheted.id} changed state.',
      );
    }
    if (claimed.isAdult && !ratcheted.isAdult) {
      coverStore.ratchetCanonicalMediaAdult(claimed.mediaId);
    }

    final requester = claimed.requestedByUserId != null
        ? database.getUserById(claimed.requestedByUserId!)
        : null;
    try {
      await _dispatchTranslationOnly(
        claimed,
        instance,
        requesterUsername: requester?.username ?? actor.username,
      );
    } catch (_) {
      database.transitionIfAccepted(
        claimed.id,
        predicate: (current) =>
            current.options['_translationDispatching'] == true,
        optionsTransform: (current) {
          final next = Map<String, Object?>.from(current.options);
          next.remove('_translationDispatching');
          return next;
        },
        now: _clock(),
      );
      rethrow;
    }

    final updated =
        database.transitionIfAccepted(
          claimed.id,
          predicate: (current) => current.fulfillmentInstanceId == null,
          fulfillmentInstanceId: instance.id,
          optionsTransform: (current) =>
              <String, Object?>{...current.options, 'translate': true}
                ..remove('_translationDispatching'),
          now: _clock(),
        ) ??
        database.transitionIfAccepted(
          claimed.id,
          predicate: (_) => true,
          optionsTransform: (current) =>
              <String, Object?>{...current.options, 'translate': true}
                ..remove('_translationDispatching'),
          now: _clock(),
        ) ??
        claimed;
    return _serializeRequest(
      updated,
      includeAdminFields: actor.role == UserRole.admin,
    );
  }

  /// Creates a translation-only request for an already-available title with no
  /// prior request. Dispatches immediately for admins and `autoApprove` users;
  /// creates a pending request enforcing rolling quota for regular users.
  Future<Map<String, Object?>> createTranslationRequest({
    required UserRecord requester,
    required bool serverAllowAdult,
    required Map<String, Object?> payload,
  }) async {
    final mediaType = PortalSerializers.parseMediaType(
      PortalSerializers.requireString(payload, 'mediaType'),
    );
    final providerId = PortalSerializers.requireString(
      payload,
      'providerId',
    ).toLowerCase();
    final externalId = PortalSerializers.requireString(payload, 'externalId');
    final title = PortalSerializers.requireString(payload, 'title');
    final rawIsAdult = payload['isAdult'];
    if (rawIsAdult is! bool) {
      throw const ValidationError(
        'Field "isAdult" must be explicitly supplied as a boolean.',
      );
    }

    final coverUrl = PortalSerializers.optionalString(payload, 'coverUrl');
    _validateCoverUrl(coverUrl);
    final sourceUrl = _parseSourceUrl(payload);
    final rawIs4k = payload['is4k'];
    if (rawIs4k != null && rawIs4k is! bool) {
      throw const ValidationError('Field "is4k" must be a boolean.');
    }
    final is4k = rawIs4k == true;

    final requestedInstanceId = _parseOptionalNonBlankString(
      payload,
      'targetInstanceId',
    );
    if (requestedInstanceId != null && requester.role != UserRole.admin) {
      throw const ForbiddenError(
        'Only administrators can specify custom routing options.',
      );
    }
    ServiceInstanceRecord? targetInstance;
    if (requestedInstanceId != null) {
      targetInstance = database.getInstanceById(requestedInstanceId);
      if (targetInstance == null || !targetInstance.enabled) {
        throw NotFoundError(
          'Service instance "$requestedInstanceId" was not found or is disabled.',
        );
      }
    }

    final externalIds = _parseOptionalExternalIds(payload);
    final mediaId = CanonicalMediaId(
      mediaType: mediaType,
      providerId: providerId,
      externalId: externalId,
    );
    final isAdult =
        rawIsAdult ||
        (database.getLibraryItem(mediaId)?.isAdult ?? false) ||
        database.hasAdultRequestForMedia(mediaId) ||
        coverStore.isCanonicalMediaAdult(mediaId) ||
        coverStore.isCoverUrlAdult(coverUrl) ||
        (targetInstance?.isAdult ?? false);

    if (!AdultPolicy.canView(
      isAdult: isAdult,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: requester.allowAdult,
    )) {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }

    final enabledDomains = PortalSerializers.readEnabledDomains(database);
    if (!enabledDomains.contains(mediaType)) {
      throw ForbiddenError(
        'Media domain "${mediaType.wireValue}" is currently disabled.',
        code: 'domain_disabled',
      );
    }
    if (targetInstance != null) {
      _validateTargetInstance(targetInstance, mediaType);
    }

    final sanitizedOptions = <String, Object?>{
      if (payload['options'] is Map)
        for (final entry in (payload['options'] as Map).entries)
          if (entry.key is String && !_reservedOptionKeys.contains(entry.key))
            entry.key as String: entry.value,
    };
    _validateTranslationOptions(sanitizedOptions);
    final note = PortalSerializers.optionalString(payload, 'note');
    final options = <String, Object?>{
      ...sanitizedOptions,
      'coverUrl': ?coverUrl,
      'note': ?note,
      'targetInstanceId': ?requestedInstanceId,
      'sourceUrl': ?sourceUrl,
      'translate': true,
      'translateOnly': true,
      'is4k': is4k,
      if (externalIds.isNotEmpty) 'externalIds': externalIds,
    };

    final shouldAutoApprove =
        requester.role == UserRole.admin || requester.autoApprove;
    final initialStatus = shouldAutoApprove
        ? RequestStatus.approved
        : RequestStatus.pending;
    final now = _clock();
    final effectiveQuota =
        requester.quotaLimit ?? PortalSerializers.readDefaultQuota(database);
    final windowStart = now.toUtc().subtract(
      Duration(days: requester.quotaWindowDays),
    );

    var record = database.createMediaRequestWithQuota(
      mediaId: mediaId,
      title: title,
      isAdult: isAdult,
      allowAdult: AdultPolicy.effectiveAllowAdult(
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: requester.allowAdult,
      ),
      requestedByUserId: requester.id,
      enforceQuota: requester.role != UserRole.admin,
      quotaLimit: effectiveQuota,
      quotaWindowStartUtc: windowStart,
      status: initialStatus,
      fulfillmentInstanceId: requestedInstanceId,
      stage: shouldAutoApprove ? 'approved' : 'pending_approval',
      options: options,
      now: now,
    );
    if (record.isAdult) {
      database.ratchetLibraryItemAdult(mediaId, now: now);
    }

    if (shouldAutoApprove) {
      record = await _dispatchRequest(
        record,
        requesterUsername: requester.username,
        requestedInstanceId: requestedInstanceId,
      );
    }

    if (shouldAutoApprove && record.status == RequestStatus.failed) {
      await sendNotification(
        NotificationEvent(
          eventType: 'request_failed',
          title: 'Translation request failed: ${record.title}',
          message:
              record.error ??
              'Failed to dispatch translation request by ${requester.username}.',
          isAdult: record.isAdult,
          mediaType: record.mediaType,
          timestamp: _clock(),
        ),
      );
    } else if (shouldAutoApprove) {
      await sendNotification(
        NotificationEvent(
          eventType: 'request_approved',
          title: 'Translation requested: ${record.title}',
          message:
              'KeigoSub translation requested by ${requester.username} (${mediaType.wireValue}).',
          isAdult: record.isAdult,
          mediaType: record.mediaType,
          timestamp: _clock(),
        ),
      );
    } else {
      await sendNotification(
        NotificationEvent(
          eventType: 'request_pending',
          title: 'Translation request pending approval: ${record.title}',
          message:
              'Requested by ${requester.username} (${mediaType.wireValue}).',
          isAdult: record.isAdult,
          mediaType: record.mediaType,
          timestamp: _clock(),
        ),
      );
    }

    return _serializeRequest(
      record,
      includeAdminFields: requester.role == UserRole.admin,
    );
  }

  /// Edits routing/options on a `pending` or unassigned `approved` request.
  /// Admin only.
  Map<String, Object?> updateRequest({
    required UserRecord admin,
    required bool serverAllowAdult,
    required int requestId,
    required Map<String, Object?> payload,
  }) {
    if (admin.role != UserRole.admin) {
      throw const ForbiddenError('Administrator privileges required.');
    }
    final existing = database.getMediaRequestById(requestId);
    if (existing == null) {
      throw NotFoundError('Media request $requestId was not found.');
    }
    final ratcheted = _enforceRequestAdultPolicy(
      existing,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: admin.allowAdult,
    );
    final isEditable =
        ratcheted.status == RequestStatus.pending ||
        (ratcheted.status == RequestStatus.approved &&
            ratcheted.fulfillmentInstanceId == null);
    if (!isEditable) {
      throw ConflictError(
        'Only pending or unassigned approved requests can be edited (current status: ${ratcheted.status.wireValue}).',
      );
    }

    final nextOptions = Map<String, Object?>.from(ratcheted.options);
    if (payload.containsKey('targetInstanceId')) {
      final rawTarget = payload['targetInstanceId'];
      if (rawTarget == null ||
          (rawTarget is String && rawTarget.trim().isEmpty)) {
        nextOptions.remove('targetInstanceId');
      } else {
        if (rawTarget is! String) {
          throw const ValidationError(
            'Field "targetInstanceId" must be a non-empty string.',
          );
        }
        final targetId = rawTarget.trim();
        final targetInstance = database.getInstanceById(targetId);
        if (targetInstance == null || !targetInstance.enabled) {
          throw NotFoundError(
            'Service instance "$targetId" was not found or is disabled.',
          );
        }
        _validateTargetInstance(targetInstance, ratcheted.mediaType);
        final effectiveIsAdult = ratcheted.isAdult || targetInstance.isAdult;
        if (!AdultPolicy.canView(
          isAdult: effectiveIsAdult,
          serverAllowAdult: serverAllowAdult,
          userAllowAdult: admin.allowAdult,
        )) {
          throw const ForbiddenError(
            'Adult content is disabled for this account.',
            code: 'adult_policy_denied',
          );
        }
        if (effectiveIsAdult && !ratcheted.isAdult) {
          database.ratchetRequestAdult(ratcheted.id, now: _clock());
          coverStore.ratchetCanonicalMediaAdult(ratcheted.mediaId);
        }
        nextOptions['targetInstanceId'] = targetId;
      }
    }

    if (payload.containsKey('rootFolderPath')) {
      final raw = payload['rootFolderPath'];
      if (raw == null || (raw is String && raw.trim().isEmpty)) {
        nextOptions.remove('rootFolderPath');
      } else {
        nextOptions['rootFolderPath'] = _parseOptionalNonBlankString(
          payload,
          'rootFolderPath',
        );
      }
    }

    if (payload.containsKey('qualityProfileId')) {
      final raw = payload['qualityProfileId'];
      if (raw == null || (raw is String && raw.trim().isEmpty)) {
        nextOptions.remove('qualityProfileId');
      } else {
        nextOptions['qualityProfileId'] = _parseOptionalQualityProfileId(
          payload,
          'qualityProfileId',
        );
      }
    }

    if (payload.containsKey('libraryId')) {
      final raw = payload['libraryId'];
      if (raw == null || (raw is String && raw.trim().isEmpty)) {
        nextOptions.remove('libraryId');
      } else {
        nextOptions['libraryId'] = _parseOptionalNonBlankString(
          payload,
          'libraryId',
        );
      }
    }

    if (payload.containsKey('tags')) {
      final parsedTags = _parseOptionalTags(payload, 'tags');
      if (parsedTags.isEmpty) {
        nextOptions.remove('tags');
      } else {
        nextOptions['tags'] = parsedTags;
      }
    }

    if (payload.containsKey('seasons')) {
      final parsedSeasons = _parseOptionalSeasons(payload);
      if (parsedSeasons == null) {
        nextOptions.remove('seasons');
      } else {
        nextOptions['seasons'] = parsedSeasons;
      }
    }

    if (payload.containsKey('monitorType')) {
      final parsedMonitorType = _parseOptionalMonitorType(payload);
      if (parsedMonitorType == null) {
        nextOptions.remove('monitorType');
      } else {
        nextOptions['monitorType'] = parsedMonitorType;
      }
    }

    if (payload.containsKey('translate')) {
      final raw = payload['translate'];
      if (raw is! bool) {
        throw const ValidationError('Field "translate" must be a boolean.');
      }
      nextOptions['translate'] = raw;
    }

    if (payload.containsKey('is4k')) {
      final raw = payload['is4k'];
      if (raw is! bool) {
        throw const ValidationError('Field "is4k" must be a boolean.');
      }
      nextOptions['is4k'] = raw;
    }

    if (payload.containsKey('note')) {
      final raw = payload['note'];
      if (raw == null || (raw is String && raw.trim().isEmpty)) {
        nextOptions.remove('note');
      } else if (raw is! String) {
        throw const ValidationError('Field "note" must be a string.');
      } else {
        nextOptions['note'] = raw.trim();
      }
    }

    final updated = database.requests.updateMediaRequest(
      ratcheted.id,
      options: nextOptions,
      now: _clock(),
    );
    return _serializeRequest(updated, includeAdminFields: true);
  }

  /// Deletes a terminal media request (`available`, `declined`, `cancelled`,
  /// `failed`), preserving rolling `quota_usage_events` history. Admin only.
  void deleteRequest({
    required UserRecord admin,
    required bool serverAllowAdult,
    required int requestId,
  }) {
    if (admin.role != UserRole.admin) {
      throw const ForbiddenError('Administrator privileges required.');
    }
    final existing = database.getMediaRequestById(requestId);
    if (existing == null) {
      throw NotFoundError('Media request $requestId was not found.');
    }
    final ratcheted = _enforceRequestAdultPolicy(
      existing,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: admin.allowAdult,
    );
    const terminalStatuses = <RequestStatus>{
      RequestStatus.available,
      RequestStatus.denied,
      RequestStatus.cancelled,
      RequestStatus.failed,
    };
    if (!terminalStatuses.contains(ratcheted.status)) {
      throw ConflictError(
        'Only terminal requests can be deleted (current status: ${PortalSerializers.requestStatusForClient(ratcheted.status)}).',
      );
    }
    database.requests.deleteMediaRequest(ratcheted.id);
  }

  /// Approves a pending request and dispatches it to the matching fulfillment
  /// or `*arr` instance. Admin only.
  Future<Map<String, Object?>> approveRequest({
    required UserRecord admin,
    required bool serverAllowAdult,
    required int requestId,
    String? targetInstanceId,
  }) async {
    if (admin.role != UserRole.admin) {
      throw const ForbiddenError('Administrator privileges required.');
    }
    final existing = database.getMediaRequestById(requestId);
    if (existing == null) {
      throw NotFoundError('Media request $requestId was not found.');
    }
    final rawOptionTarget = existing.options['targetInstanceId'];
    final trimmedOverrideTarget =
        targetInstanceId != null && targetInstanceId.trim().isNotEmpty
        ? targetInstanceId.trim()
        : null;
    final resolvedTargetInstanceId =
        trimmedOverrideTarget ??
        (rawOptionTarget is String && rawOptionTarget.trim().isNotEmpty
            ? rawOptionTarget.trim()
            : existing.fulfillmentInstanceId);
    final existingIsAdult = _resolveRequestAdult(existing);
    if (!AdultPolicy.canView(
      isAdult: existingIsAdult,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: admin.allowAdult,
    )) {
      if (!existing.isAdult) {
        database.ratchetRequestAdult(existing.id, now: _clock());
        coverStore.ratchetCanonicalMediaAdult(existing.mediaId);
      }
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }
    if (existing.status != RequestStatus.pending) {
      throw ConflictError(
        'Only pending requests can be approved (current status: ${existing.status.wireValue}).',
      );
    }
    ServiceInstanceRecord? resolvedTargetInstance;
    if (resolvedTargetInstanceId != null &&
        resolvedTargetInstanceId.isNotEmpty) {
      resolvedTargetInstance = database.getInstanceById(
        resolvedTargetInstanceId,
      );
      if (resolvedTargetInstance == null || !resolvedTargetInstance.enabled) {
        throw NotFoundError(
          'Service instance "$resolvedTargetInstanceId" was not found or is disabled.',
        );
      }
      _validateTargetInstance(resolvedTargetInstance, existing.mediaType);
    }
    final effectiveIsAdult =
        existingIsAdult || (resolvedTargetInstance?.isAdult ?? false);
    if (!AdultPolicy.canView(
      isAdult: effectiveIsAdult,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: admin.allowAdult,
    )) {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }
    if (effectiveIsAdult && !existing.isAdult) {
      database.ratchetRequestAdult(existing.id, now: _clock());
      coverStore.ratchetCanonicalMediaAdult(existing.mediaId);
    }
    var updated = database.approvePendingMediaRequest(requestId, now: _clock());
    final requester = existing.requestedByUserId != null
        ? database.getUserById(existing.requestedByUserId!)
        : null;
    updated = await _dispatchRequest(
      updated,
      requesterUsername: requester?.username ?? admin.username,
      requestedInstanceId: resolvedTargetInstanceId,
    );
    if (updated.status == RequestStatus.failed) {
      await sendNotification(
        NotificationEvent(
          eventType: 'request_failed',
          title: 'Request failed: ${updated.title}',
          message: updated.error ?? 'Dispatch failed after approval.',
          isAdult: effectiveIsAdult,
          mediaType: updated.mediaType,
          timestamp: _clock(),
        ),
      );
    } else {
      await sendNotification(
        NotificationEvent(
          eventType: 'request_approved',
          title: 'Request approved: ${updated.title}',
          message: 'Approved by ${admin.username}.',
          isAdult: effectiveIsAdult,
          mediaType: updated.mediaType,
          timestamp: _clock(),
        ),
      );
    }
    return _serializeRequest(updated, includeAdminFields: true);
  }

  /// Dispatches a stranded unassigned `approved` request to an enabled
  /// matching acquisition instance. Admin only.
  Future<Map<String, Object?>> dispatchRequest({
    required UserRecord admin,
    required bool serverAllowAdult,
    required int requestId,
    Map<String, Object?> payload = const <String, Object?>{},
  }) async {
    if (admin.role != UserRole.admin) {
      throw const ForbiddenError('Administrator privileges required.');
    }
    final existing = database.getMediaRequestById(requestId);
    if (existing == null) {
      throw NotFoundError('Media request $requestId was not found.');
    }
    final ratcheted = _enforceRequestAdultPolicy(
      existing,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: admin.allowAdult,
    );
    if (ratcheted.status != RequestStatus.approved ||
        ratcheted.fulfillmentInstanceId != null ||
        ratcheted.stage == 'dispatching') {
      throw ConflictError(
        'Only unassigned approved requests can be dispatched (current status: ${ratcheted.status.wireValue}).',
      );
    }

    final targetInstanceId = _parseOptionalNonBlankString(
      payload,
      'targetInstanceId',
    );
    final rootFolderPath = _parseOptionalNonBlankString(
      payload,
      'rootFolderPath',
    );
    final qualityProfileId = _parseOptionalQualityProfileId(
      payload,
      'qualityProfileId',
    );
    final libraryId = _parseOptionalNonBlankString(payload, 'libraryId');
    final requestTags = _parseOptionalTags(payload, 'tags');

    if (targetInstanceId != null) {
      final validatedTarget = database.getInstanceById(targetInstanceId);
      if (validatedTarget == null || !validatedTarget.enabled) {
        throw NotFoundError(
          'Service instance "$targetInstanceId" was not found or is disabled.',
        );
      }
      _validateTargetInstance(validatedTarget, ratcheted.mediaType);
      if (!AdultPolicy.canView(
        isAdult: ratcheted.isAdult || validatedTarget.isAdult,
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: admin.allowAdult,
      )) {
        throw const ForbiddenError(
          'Adult content is disabled for this account.',
          code: 'adult_policy_denied',
        );
      }
    }

    Map<String, Object?> applyDispatchOptions(MediaRequestRecord current) {
      final nextOptions = Map<String, Object?>.from(current.options);
      if (targetInstanceId != null) {
        nextOptions['targetInstanceId'] = targetInstanceId;
      }
      if (rootFolderPath != null) {
        nextOptions['rootFolderPath'] = rootFolderPath;
      }
      if (qualityProfileId != null) {
        nextOptions['qualityProfileId'] = qualityProfileId;
      }
      if (libraryId != null) {
        nextOptions['libraryId'] = libraryId;
      }
      if (payload.containsKey('tags')) {
        if (requestTags.isEmpty) {
          nextOptions.remove('tags');
        } else {
          nextOptions['tags'] = requestTags;
        }
      }
      return nextOptions;
    }

    final candidateOptions = applyDispatchOptions(ratcheted);
    final candidate = MediaRequestRecord(
      id: ratcheted.id,
      mediaType: ratcheted.mediaType,
      providerId: ratcheted.providerId,
      externalId: ratcheted.externalId,
      title: ratcheted.title,
      isAdult: ratcheted.isAdult,
      requestedByUserId: ratcheted.requestedByUserId,
      status: ratcheted.status,
      fulfillmentInstanceId: ratcheted.fulfillmentInstanceId,
      remoteRequestId: ratcheted.remoteRequestId,
      progressPercent: ratcheted.progressPercent,
      stage: ratcheted.stage,
      message: ratcheted.message,
      error: ratcheted.error,
      releaseOverride: ratcheted.releaseOverride,
      options: candidateOptions,
      createdAt: ratcheted.createdAt,
      updatedAt: ratcheted.updatedAt,
    );

    final effectiveTargetId =
        targetInstanceId ??
        (candidateOptions['targetInstanceId'] is String
            ? (candidateOptions['targetInstanceId'] as String).trim()
            : null);
    final selected = _selectDispatchInstance(
      candidate,
      requestedInstanceId:
          effectiveTargetId != null && effectiveTargetId.isNotEmpty
          ? effectiveTargetId
          : null,
    );
    if (selected == null) {
      database.transitionIfAccepted(
        ratcheted.id,
        predicate: (current) =>
            current.status == RequestStatus.approved &&
            current.fulfillmentInstanceId == null &&
            current.stage != 'dispatching',
        status: RequestStatus.approved,
        stage: 'approved',
        message: 'No enabled matching service instance is configured.',
        now: _clock(),
      );
      throw const ValidationError(
        'No enabled matching service instance is configured.',
      );
    }
    if (!AdultPolicy.canView(
      isAdult: ratcheted.isAdult || selected.isAdult,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: admin.allowAdult,
    )) {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }

    final claimed = database.transitionIfAccepted(
      ratcheted.id,
      predicate: (current) =>
          current.status == RequestStatus.approved &&
          current.fulfillmentInstanceId == null &&
          current.stage != 'dispatching',
      status: RequestStatus.approved,
      fulfillmentInstanceId: selected.id,
      stage: 'dispatching',
      ratchetAdult: selected.isAdult,
      optionsTransform: applyDispatchOptions,
      now: _clock(),
    );
    if (claimed == null) {
      throw ConflictError(
        'Only unassigned approved requests can be dispatched (current request: ${ratcheted.id}).',
      );
    }
    if (claimed.isAdult && !ratcheted.isAdult) {
      coverStore.ratchetCanonicalMediaAdult(claimed.mediaId);
    }

    final requester = claimed.requestedByUserId != null
        ? database.getUserById(claimed.requestedByUserId!)
        : null;
    final MediaRequestRecord updated;
    try {
      updated = await _dispatchRequest(
        claimed,
        requesterUsername: requester?.username ?? admin.username,
        requestedInstanceId: selected.id,
      );
    } catch (_) {
      database.transitionIfAccepted(
        claimed.id,
        predicate: (current) =>
            current.status == RequestStatus.approved &&
            current.stage == 'dispatching',
        stage: 'approved',
        clearFulfillmentInstanceId: true,
        now: _clock(),
      );
      rethrow;
    }
    return _serializeRequest(updated, includeAdminFields: true);
  }

  /// Declines a pending request. Admin only.
  Future<Map<String, Object?>> declineRequest({
    required UserRecord admin,
    required bool serverAllowAdult,
    required int requestId,
  }) async {
    if (admin.role != UserRole.admin) {
      throw const ForbiddenError('Administrator privileges required.');
    }
    final existing = database.getMediaRequestById(requestId);
    if (existing == null) {
      throw NotFoundError('Media request $requestId was not found.');
    }
    final ratcheted = _enforceRequestAdultPolicy(
      existing,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: admin.allowAdult,
    );
    final effectiveIsAdult = ratcheted.isAdult;
    final updated = database.transitionIfAccepted(
      requestId,
      predicate: (current) => current.status == RequestStatus.pending,
      status: RequestStatus.denied,
      stage: 'declined',
      clearMessage: true,
      now: _clock(),
    );
    if (updated == null) {
      final latest = database.getMediaRequestById(requestId);
      if (latest == null) {
        throw NotFoundError('Media request $requestId was not found.');
      }
      throw ConflictError(
        'Only pending requests can be declined (current status: ${latest.status.wireValue}).',
      );
    }
    await sendNotification(
      NotificationEvent(
        eventType: 'request_declined',
        title: 'Request declined: ${updated.title}',
        message: 'Declined by ${admin.username}.',
        isAdult: effectiveIsAdult,
        mediaType: updated.mediaType,
        timestamp: _clock(),
      ),
    );
    return _serializeRequest(updated);
  }

  /// Cancels a request. Idempotent on `cancelled`; returns `409 Conflict` on
  /// terminal `available`, `denied`, or `failed` statuses.
  Future<Map<String, Object?>> cancelRequest({
    required UserRecord actor,
    required bool serverAllowAdult,
    required int requestId,
  }) async {
    final existing = database.getMediaRequestById(requestId);
    if (existing == null) {
      throw NotFoundError('Media request $requestId was not found.');
    }
    if (actor.role != UserRole.admin &&
        existing.requestedByUserId != actor.id) {
      throw const ForbiddenError('You can only cancel your own requests.');
    }
    final ratcheted = _enforceRequestAdultPolicy(
      existing,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: actor.allowAdult,
    );
    if (ratcheted.status == RequestStatus.cancelled) {
      return _serializeRequest(ratcheted);
    }
    if (ratcheted.status == RequestStatus.available ||
        ratcheted.status == RequestStatus.denied ||
        ratcheted.status == RequestStatus.failed) {
      throw ConflictError(
        'Cannot cancel request in terminal status "${PortalSerializers.requestStatusForClient(ratcheted.status)}".',
      );
    }

    if (ratcheted.fulfillmentInstanceId != null &&
        ratcheted.remoteRequestId != null) {
      final instance = database.getInstanceById(
        ratcheted.fulfillmentInstanceId!,
      );
      if (instance != null &&
          instance.enabled &&
          (instance.kind == ServiceInstanceKind.inkarr ||
              instance.kind == ServiceInstanceKind.phonarr)) {
        final client = integrationService.createFulfillmentClient(instance);
        try {
          await client.cancelRequest(ratcheted.remoteRequestId!);
        } on Object catch (error) {
          _logger.warning(
            'Best-effort remote cancel failed for request=${ratcheted.id}: '
            '${redactor.redactString(error.toString())}',
          );
        } finally {
          client.close();
        }
      }
    }

    final updated = database.transitionIfAccepted(
      requestId,
      predicate: (current) =>
          current.status != RequestStatus.cancelled &&
          current.status != RequestStatus.available &&
          current.status != RequestStatus.denied &&
          current.status != RequestStatus.failed,
      status: RequestStatus.cancelled,
      stage: 'cancelled',
      clearMessage: true,
      now: _clock(),
    );
    if (updated == null) {
      final latest = database.getMediaRequestById(requestId);
      if (latest == null) {
        throw NotFoundError('Media request $requestId was not found.');
      }
      if (latest.status == RequestStatus.cancelled) {
        return _serializeRequest(latest);
      }
      throw ConflictError(
        'Cannot cancel request in terminal status "${PortalSerializers.requestStatusForClient(latest.status)}".',
      );
    }
    return _serializeRequest(updated);
  }

  /// Applies a monotonic fulfillment status update (shared by inbound
  /// webhooks and background polling), ratcheting adult flags, optionally
  /// upserting the promoted library item on `available`, and dispatching
  /// isolated terminal notifications.
  Future<({MediaRequestRecord record, bool applied})>
  applyFulfillmentStatusUpdate({
    required MediaRequestRecord target,
    required ServiceInstanceRecord instance,
    required String rawStatus,
    required double progressPercent,
    String? remoteRequestId,
    String? stage,
    String? message,
    bool clearMessage = false,
    String? error,
    bool eventIsAdult = false,
    bool allowLibraryPromotion = true,
    String? libraryExternalId,
    Map<String, String>? libraryCanonicalIds,
    String? librarySubtitle,
    String? libraryPlaybackUrl,
    String? libraryCoverRef,
    Map<String, Object?>? libraryCapabilitiesState,
  }) async {
    final normalizedRemoteRequestId = normalizeOptionalText(remoteRequestId);
    final normalizedStage = normalizeOptionalText(stage);
    final normalizedMessage = normalizeOptionalText(message);
    final normalizedError = normalizeOptionalText(error);
    final normalizedLibraryExternalId = normalizeOptionalText(
      libraryExternalId,
    );

    final rawCoverUrl = target.options['coverUrl'];
    final coverIsAdult =
        rawCoverUrl is String && coverStore.isCoverUrlAdult(rawCoverUrl);
    final libraryMediaId = normalizedLibraryExternalId != null
        ? CanonicalMediaId(
            mediaType: target.mediaType,
            providerId: target.providerId,
            externalId: normalizedLibraryExternalId,
          )
        : null;
    final existingLibrary = libraryMediaId != null
        ? database.getLibraryItem(libraryMediaId)
        : null;
    final effectiveIsAdult =
        target.isAdult ||
        eventIsAdult ||
        instance.isAdult ||
        (existingLibrary?.isAdult ?? false) ||
        coverStore.isCanonicalMediaAdult(target.mediaId) ||
        coverIsAdult ||
        (libraryMediaId != null &&
            libraryMediaId != target.mediaId &&
            coverStore.isCanonicalMediaAdult(libraryMediaId));
    if (effectiveIsAdult) {
      if (!target.isAdult) {
        database.ratchetRequestAdult(target.id, now: _clock());
      }
      database.ratchetLibraryItemAdult(target.mediaId, now: _clock());
      coverStore.ratchetCanonicalMediaAdult(target.mediaId);
      if (libraryMediaId != null && libraryMediaId != target.mediaId) {
        database.ratchetLibraryItemAdult(libraryMediaId, now: _clock());
        coverStore.ratchetCanonicalMediaAdult(libraryMediaId);
      }
    }

    final nextStatus = parseFulfillmentStatus(rawStatus);
    final updated = database.transitionIfAccepted(
      target.id,
      predicate: (current) =>
          current.fulfillmentInstanceId == instance.id &&
          (current.remoteRequestId == null ||
              normalizedRemoteRequestId == null ||
              current.remoteRequestId == normalizedRemoteRequestId) &&
          acceptsFulfillmentUpdate(current, nextStatus, progressPercent) &&
          !((normalizedRemoteRequestId == null ||
                  current.remoteRequestId == normalizedRemoteRequestId) &&
              current.status == nextStatus &&
              current.progressPercent == progressPercent &&
              (normalizedStage == null || current.stage == normalizedStage)),
      status: nextStatus,
      remoteRequestId: normalizedRemoteRequestId,
      progressPercent: progressPercent,
      stage: normalizedStage,
      message: normalizedMessage,
      clearMessage: clearMessage && normalizedMessage == null,
      error: normalizedError,
      clearError: normalizedError == null,
      now: _clock(),
    );
    if (updated == null) {
      final latest = database.getMediaRequestById(target.id);
      if (latest == null) {
        throw const NotFoundError('Referenced media request was not found.');
      }
      if (latest.fulfillmentInstanceId != instance.id) {
        throw const ForbiddenError(
          'Webhook instance does not own the referenced media request.',
          code: 'webhook_cross_instance_forbidden',
        );
      }
      if (latest.remoteRequestId != null &&
          normalizedRemoteRequestId != null &&
          latest.remoteRequestId != normalizedRemoteRequestId) {
        throw const ForbiddenError(
          'Webhook refers to a different fulfillment job.',
        );
      }
      return (record: latest, applied: false);
    }

    if (nextStatus == RequestStatus.available &&
        libraryMediaId != null &&
        allowLibraryPromotion) {
      final sameInstance =
          existingLibrary != null && existingLibrary.instanceId == instance.id;
      final mergedCanonicalIds = <String, String>{
        if (sameInstance) ...existingLibrary.canonicalIds,
        ...?libraryCanonicalIds,
        target.providerId: target.externalId,
      };
      final mergedCapabilitiesState = _mergeCapabilitiesState(
        sameInstance
            ? existingLibrary.capabilitiesState
            : const <String, Object?>{},
        libraryCapabilitiesState ?? const <String, Object?>{},
      );
      database.upsertLibraryItem(
        id: libraryMediaId,
        canonicalIds: mergedCanonicalIds,
        title: target.title,
        subtitle:
            normalizeOptionalText(librarySubtitle) ??
            (sameInstance ? existingLibrary.subtitle : null),
        isAdult: effectiveIsAdult,
        instanceId: instance.id,
        playbackUrl:
            normalizeOptionalText(libraryPlaybackUrl) ??
            (sameInstance ? existingLibrary.playbackUrl : null),
        coverRef:
            normalizeOptionalText(libraryCoverRef) ??
            (sameInstance ? existingLibrary.coverRef : null),
        capabilitiesState: mergedCapabilitiesState,
        updatedAt: _clock(),
      );
    }

    if ((nextStatus == RequestStatus.available ||
            nextStatus == RequestStatus.failed) &&
        !allowLibraryPromotion &&
        !effectiveIsAdult) {
      _logger.warning(
        'Skipping unverified library promotion / SFW notification for '
        'request=${updated.id} status=${nextStatus.wireValue} '
        'instance=${instance.id} because job.isAdult was omitted.',
      );
    } else if (nextStatus == RequestStatus.available ||
        nextStatus == RequestStatus.failed) {
      await sendNotification(
        NotificationEvent(
          eventType: nextStatus == RequestStatus.available
              ? 'request_available'
              : 'request_failed',
          title: nextStatus == RequestStatus.available
              ? 'Now available: ${updated.title}'
              : 'Request failed: ${updated.title}',
          message: nextStatus == RequestStatus.available
              ? 'Completed by ${instance.name}.'
              : (normalizedError ?? 'Fulfillment failed in ${instance.name}.'),
          isAdult: effectiveIsAdult,
          mediaType: updated.mediaType,
          timestamp: _clock(),
        ),
      );
    }
    return (record: updated, applied: true);
  }

  /// Polls active Fulfillment requests in batches and reconciles remaining
  /// active `*arr`/Scryer requests against confirmed on-disk `library_items`.
  Future<Map<String, Object?>> pollActiveRequests() async {
    final activeRequests = database.listActiveMediaRequests();
    var updatedCount = 0;
    var errorCount = 0;

    final polledFulfillmentRequestIds = <int>{};
    final byFulfillmentInstance = <String, List<MediaRequestRecord>>{};
    for (final request in activeRequests) {
      final instanceId = request.fulfillmentInstanceId;
      final remoteId = request.remoteRequestId;
      if (instanceId == null ||
          instanceId.isEmpty ||
          remoteId == null ||
          remoteId.isEmpty) {
        continue;
      }
      final instance = database.getInstanceById(instanceId);
      if (instance != null &&
          (instance.kind == ServiceInstanceKind.inkarr ||
              instance.kind == ServiceInstanceKind.phonarr)) {
        polledFulfillmentRequestIds.add(request.id);
        if (instance.enabled) {
          byFulfillmentInstance
              .putIfAbsent(instanceId, () => <MediaRequestRecord>[])
              .add(request);
        }
      }
    }

    for (final entry in byFulfillmentInstance.entries) {
      final instance = database.getInstanceById(entry.key);
      if (instance == null || !instance.enabled) {
        continue;
      }
      final byRemoteId = <String, List<MediaRequestRecord>>{};
      for (final request in entry.value) {
        byRemoteId
            .putIfAbsent(request.remoteRequestId!, () => <MediaRequestRecord>[])
            .add(request);
      }
      final remoteIds = byRemoteId.keys.toList(growable: false);
      final client = integrationService.createFulfillmentClient(instance);
      try {
        for (var start = 0; start < remoteIds.length; start += 100) {
          final end = start + 100 < remoteIds.length
              ? start + 100
              : remoteIds.length;
          final chunk = remoteIds.sublist(start, end);
          final statuses = await client.getRequestsStatus(chunk);
          for (final job in statuses) {
            final targets = byRemoteId[job.remoteRequestId];
            if (targets == null) {
              continue;
            }
            for (final target in targets) {
              final libExternalId = normalizeOptionalText(
                job.libraryExternalId,
              );
              final outcome = await applyFulfillmentStatusUpdate(
                target: target,
                instance: instance,
                rawStatus: job.status,
                progressPercent: job.progressPercent,
                remoteRequestId: job.remoteRequestId,
                stage: job.stage,
                message: job.message,
                error: job.error,
                eventIsAdult: job.isAdult == true,
                allowLibraryPromotion:
                    job.isAdult != null || instance.isAdult || target.isAdult,
                libraryExternalId: libExternalId,
              );
              if (outcome.applied) {
                updatedCount += 1;
              }
            }
          }
        }
      } on Object catch (error) {
        errorCount += 1;
        _logger.warning(
          'Request poll failed for instance=${instance.id}: '
          '${redactor.redactString(error.toString())}',
        );
      } finally {
        client.close();
      }
    }

    // Reconcile active non-webhook / *arr / Scryer requests against confirmed library ownership.
    for (final original in activeRequests) {
      if (polledFulfillmentRequestIds.contains(original.id)) {
        continue;
      }
      final current = database.getMediaRequestById(original.id);
      if (current == null ||
          const <RequestStatus>{
                RequestStatus.submitted,
                RequestStatus.downloading,
                RequestStatus.processing,
              }.contains(current.status) ==
              false) {
        continue;
      }
      final matched = database.findMatchingLibraryItemForRequest(current);
      if (matched == null || matched.instanceId == null) {
        continue;
      }
      final effectiveIsAdult =
          _resolveRequestAdult(
            current,
            overrideTargetInstanceId: matched.instanceId,
          ) ||
          matched.isAdult ||
          coverStore.isCanonicalMediaAdult(matched.id);
      if (effectiveIsAdult) {
        if (!current.isAdult) {
          database.ratchetRequestAdult(current.id, now: _clock());
        }
        database.ratchetLibraryItemAdult(matched.id, now: _clock());
        coverStore.ratchetCanonicalMediaAdult(current.mediaId);
        coverStore.ratchetCanonicalMediaAdult(matched.id);
      }
      final updated = database.transitionIfAccepted(
        current.id,
        predicate: (latest) =>
            acceptsFulfillmentUpdate(latest, RequestStatus.available, 100),
        status: RequestStatus.available,
        progressPercent: 100,
        stage: 'available',
        clearError: true,
        now: _clock(),
      );
      if (updated != null) {
        updatedCount += 1;
        final sourceInstance = database.getInstanceById(matched.instanceId!);
        await sendNotification(
          NotificationEvent(
            eventType: 'request_available',
            title: 'Now available: ${updated.title}',
            message: sourceInstance != null
                ? 'Detected in ${sourceInstance.name}.'
                : 'Detected in synced library.',
            isAdult: effectiveIsAdult,
            mediaType: updated.mediaType,
            timestamp: _clock(),
          ),
        );
      }
    }

    return <String, Object?>{
      'checked': activeRequests.length,
      'updated': updatedCount,
      'errors': errorCount,
    };
  }

  /// Sends a notification event strictly isolating SFW and adult webhook
  /// destinations via [NotificationClient].
  Future<void> sendNotification(NotificationEvent event) async {
    final sfwUrl = database.getSetting('sfwWebhookUrl');
    final adultUrl = database.getSetting('adultWebhookUrl');
    if ((event.isAdult && (adultUrl == null || adultUrl.isEmpty)) ||
        (!event.isAdult && (sfwUrl == null || sfwUrl.isEmpty))) {
      return;
    }
    final client = NotificationClient(
      sfwWebhookUrl: sfwUrl,
      adultWebhookUrl: adultUrl,
      webhookSecret: database.getSetting('webhookSecret'),
      httpClient: notificationHttpClient,
      redactor: redactor,
      clock: _clock,
    );
    try {
      await client.send(event);
    } on Object catch (error) {
      _logger.warning(
        'Notification delivery failed for event=${event.eventType}: '
        '${redactor.redactString(error.toString())}',
      );
    } finally {
      client.close();
    }
  }

  /// Maps Fulfillment Protocol v1 status strings to [RequestStatus].
  static RequestStatus parseFulfillmentStatus(String rawStatus) {
    return switch (rawStatus.trim().toLowerCase()) {
      'pending' => RequestStatus.pending,
      'approved' => RequestStatus.approved,
      'queued' || 'submitted' => RequestStatus.submitted,
      'downloading' => RequestStatus.downloading,
      'processing' => RequestStatus.processing,
      'available' || 'completed' => RequestStatus.available,
      'failed' || 'error' => RequestStatus.failed,
      'cancelled' || 'canceled' => RequestStatus.cancelled,
      'denied' || 'declined' => RequestStatus.denied,
      _ => RequestStatus.processing,
    };
  }

  Future<MediaRequestRecord> _dispatchRequest(
    MediaRequestRecord request, {
    required String requesterUsername,
    String? requestedInstanceId,
  }) async {
    final instance = _selectDispatchInstance(
      request,
      requestedInstanceId: requestedInstanceId,
    );
    if (instance == null) {
      return database.updateMediaRequest(
        request.id,
        status: RequestStatus.approved,
        stage: 'approved',
        message: 'No enabled matching service instance is configured.',
        now: _clock(),
      );
    }

    try {
      if (request.options['translateOnly'] == true) {
        final job = await _dispatchTranslationOnly(
          request,
          instance,
          requesterUsername: requesterUsername,
        );
        if (job != null) {
          final nextStatus = parseFulfillmentStatus(job.status);
          final normalizedMessage = normalizeOptionalText(job.message);
          final normalizedError = normalizeOptionalText(job.error);
          return database.transitionIfAccepted(
                request.id,
                predicate: (current) =>
                    acceptsFulfillmentUpdate(
                      current,
                      nextStatus,
                      job.progressPercent,
                    ) &&
                    (current.remoteRequestId == null ||
                        current.remoteRequestId == job.remoteRequestId),
                status: nextStatus,
                fulfillmentInstanceId: instance.id,
                remoteRequestId: normalizeOptionalText(job.remoteRequestId),
                progressPercent: job.progressPercent,
                stage: normalizeOptionalText(job.stage),
                message: normalizedMessage,
                clearMessage: normalizedMessage == null,
                error: normalizedError,
                now: _clock(),
              ) ??
              database.getMediaRequestById(request.id) ??
              request;
        }
        return database.transitionIfAccepted(
              request.id,
              predicate: (current) => acceptsFulfillmentUpdate(
                current,
                RequestStatus.available,
                100,
              ),
              status: RequestStatus.available,
              fulfillmentInstanceId: instance.id,
              progressPercent: 100,
              stage: 'translation_requested',
              message: 'KeigoSub translation requested via ${instance.name}.',
              clearError: true,
              now: _clock(),
            ) ??
            database.getMediaRequestById(request.id) ??
            request;
      }
      switch (instance.kind) {
        case ServiceInstanceKind.radarr:
          return await _dispatchRadarr(request, instance);
        case ServiceInstanceKind.sonarr:
        case ServiceInstanceKind.whisparr:
          return await _dispatchSonarr(request, instance);
        case ServiceInstanceKind.scryer:
          return await _dispatchScryer(request, instance);
        case ServiceInstanceKind.inkarr:
        case ServiceInstanceKind.phonarr:
          return await _dispatchFulfillment(
            request,
            instance,
            requesterUsername: requesterUsername,
          );
        case ServiceInstanceKind.jellyfin:
        case ServiceInstanceKind.komga:
        case ServiceInstanceKind.shoko:
          return database.transitionIfAccepted(
                request.id,
                predicate: (current) => acceptsFulfillmentUpdate(
                  current,
                  RequestStatus.failed,
                  current.progressPercent,
                ),
                status: RequestStatus.failed,
                stage: 'failed',
                clearMessage: true,
                error:
                    'Read-only media server "${instance.kind.wireValue}" cannot accept requests.',
                now: _clock(),
              ) ??
              database.getMediaRequestById(request.id) ??
              request;
      }
    } on Object catch (error) {
      return database.transitionIfAccepted(
            request.id,
            predicate: (current) => acceptsFulfillmentUpdate(
              current,
              RequestStatus.failed,
              current.progressPercent,
            ),
            status: RequestStatus.failed,
            fulfillmentInstanceId: instance.id,
            stage: 'failed',
            clearMessage: true,
            error: redactor.redactString(error.toString()),
            now: _clock(),
          ) ??
          database.getMediaRequestById(request.id) ??
          request;
    }
  }

  ServiceInstanceRecord? _selectDispatchInstance(
    MediaRequestRecord request, {
    String? requestedInstanceId,
  }) {
    if (requestedInstanceId != null && requestedInstanceId.trim().isNotEmpty) {
      final candidate = database.getInstanceById(requestedInstanceId.trim());
      if (candidate == null || !candidate.enabled) {
        throw NotFoundError(
          'Target instance "$requestedInstanceId" was not found or is disabled.',
        );
      }
      return candidate;
    }

    final is4k = request.options['is4k'] == true;
    switch (request.mediaType) {
      case MediaType.movie:
        return integrationService.selectPreferredInstance(
              ServiceInstanceKind.radarr,
              isAdult: request.isAdult,
              is4k: is4k,
              mediaType: request.mediaType,
            ) ??
            integrationService.selectPreferredInstance(
              ServiceInstanceKind.scryer,
              isAdult: request.isAdult,
              is4k: is4k,
              mediaType: request.mediaType,
            );
      case MediaType.tv:
        if (request.isAdult) {
          return integrationService.selectPreferredInstance(
                ServiceInstanceKind.whisparr,
                isAdult: true,
                is4k: is4k,
                mediaType: request.mediaType,
              ) ??
              integrationService.selectPreferredInstance(
                ServiceInstanceKind.sonarr,
                isAdult: true,
                is4k: is4k,
                mediaType: request.mediaType,
              ) ??
              integrationService.selectPreferredInstance(
                ServiceInstanceKind.scryer,
                isAdult: true,
                is4k: is4k,
                mediaType: request.mediaType,
              );
        }
        return integrationService.selectPreferredInstance(
              ServiceInstanceKind.sonarr,
              isAdult: false,
              is4k: is4k,
              mediaType: request.mediaType,
            ) ??
            integrationService.selectPreferredInstance(
              ServiceInstanceKind.scryer,
              isAdult: false,
              is4k: is4k,
              mediaType: request.mediaType,
            );
      case MediaType.anime:
        return integrationService.selectPreferredInstance(
              ServiceInstanceKind.scryer,
              isAdult: request.isAdult,
              is4k: is4k,
              mediaType: request.mediaType,
            ) ??
            integrationService.selectPreferredInstance(
              ServiceInstanceKind.sonarr,
              isAdult: request.isAdult,
              is4k: is4k,
              mediaType: request.mediaType,
            );
      case MediaType.manga:
        return integrationService.selectPreferredInstance(
          ServiceInstanceKind.inkarr,
          isAdult: request.isAdult,
          is4k: is4k,
          mediaType: request.mediaType,
        );
      case MediaType.audio:
        return integrationService.selectPreferredInstance(
          ServiceInstanceKind.phonarr,
          isAdult: request.isAdult,
          is4k: is4k,
          mediaType: request.mediaType,
        );
    }
  }

  Future<MediaRequestRecord> _dispatchRadarr(
    MediaRequestRecord request,
    ServiceInstanceRecord instance,
  ) async {
    final tmdbId =
        (request.providerId == 'tmdb'
            ? int.tryParse(request.externalId)
            : null) ??
        _extractNumericExternalId(request.options, 'tmdbId');
    if (tmdbId == null) {
      throw const ValidationError(
        'Radarr dispatch requires a numeric TMDB externalId.',
      );
    }
    final client = RadarrClient(
      baseUrl: instance.baseUrl,
      apiKey: instance.apiKey ?? '',
      httpClient: httpClient,
      redactor: redactor,
    );
    try {
      final (rootFolder, profileId) = await _resolveArrDefaults(
        instance,
        request,
        client,
      );
      final tagIds = <int>[];
      for (final label in _mergeTags(instance, request)) {
        final id = await client.ensureTag(label);
        if (!tagIds.contains(id)) {
          tagIds.add(id);
        }
      }
      final added = await client.addMovie(
        tmdbId: tmdbId,
        title: request.title,
        rootFolderPath: rootFolder,
        qualityProfileId: profileId,
        tags: tagIds,
      );
      return _markSubmitted(
        request,
        instance,
        remoteRequestId: '${added.id}',
        progressPercent: 10,
        stage: 'submitted',
      );
    } finally {
      client.close();
    }
  }

  Future<MediaRequestRecord> _dispatchSonarr(
    MediaRequestRecord request,
    ServiceInstanceRecord instance,
  ) async {
    final tvdbId =
        _extractNumericExternalId(request.options, 'tvdbId') ??
        (request.providerId == 'tvdb'
            ? int.tryParse(request.externalId)
            : null);
    if (tvdbId == null) {
      throw ValidationError(
        'Sonarr dispatch requires a numeric tvdbId (not available for this ${request.providerId} item).',
      );
    }
    final client = SonarrClient(
      baseUrl: instance.baseUrl,
      apiKey: instance.apiKey ?? '',
      serviceName: instance.kind == ServiceInstanceKind.whisparr
          ? 'Whisparr'
          : 'Sonarr',
      httpClient: httpClient,
      redactor: redactor,
    );
    try {
      final requestedSeasons = _readRequestedSeasons(request.options);
      final rawMonitorType = request.options['monitorType'];
      final monitorType = rawMonitorType is String ? rawMonitorType : null;
      final monitorMode = _mapSonarrMonitorMode(
        monitorType,
        hasSpecificSeasons: requestedSeasons != null,
      );
      final existing = await client.findSeriesByTvdbId(tvdbId);
      if (existing != null) {
        final existingId = existing['id'];
        if (existingId is! int || existingId <= 0) {
          throw const UpstreamError(
            'Sonarr returned an existing series without a valid id.',
          );
        }
        final updatedPayload = Map<String, Object?>.from(existing);
        final rawExistingSeasons = existing['seasons'];
        final updatedSeasons = <Map<String, Object?>>[
          if (rawExistingSeasons is List)
            for (final entry in rawExistingSeasons)
              if (entry is Map) Map<String, Object?>.from(entry),
        ];
        final seasonsToSearch = <int>[];
        if (requestedSeasons != null) {
          for (final seasonNumber in requestedSeasons) {
            final index = updatedSeasons.indexWhere(
              (season) => season['seasonNumber'] == seasonNumber,
            );
            if (index >= 0) {
              updatedSeasons[index] = <String, Object?>{
                ...updatedSeasons[index],
                'monitored': true,
              };
            } else {
              updatedSeasons.add(<String, Object?>{
                'seasonNumber': seasonNumber,
                'monitored': true,
              });
            }
            seasonsToSearch.add(seasonNumber);
          }
        } else {
          for (var index = 0; index < updatedSeasons.length; index += 1) {
            final seasonNumber = updatedSeasons[index]['seasonNumber'];
            if (seasonNumber is int && seasonNumber > 0) {
              final wasMonitored = updatedSeasons[index]['monitored'] == true;
              updatedSeasons[index] = <String, Object?>{
                ...updatedSeasons[index],
                'monitored': true,
              };
              if (!wasMonitored) {
                seasonsToSearch.add(seasonNumber);
              }
            }
          }
        }
        updatedPayload['seasons'] = updatedSeasons;
        final existingTagIds = <int>[
          if (existing['tags'] is List)
            for (final entry in existing['tags'] as List)
              if (entry is int && entry > 0) entry,
        ];
        final mergedTagIds = <int>[...existingTagIds];
        for (final label in _mergeTags(instance, request)) {
          final id = await client.ensureTag(label);
          if (!mergedTagIds.contains(id)) {
            mergedTagIds.add(id);
          }
        }
        if (mergedTagIds.isNotEmpty) {
          updatedPayload['tags'] = mergedTagIds;
        }
        await client.updateSeries(updatedPayload);
        for (final seasonNumber in seasonsToSearch) {
          await client.triggerSeasonSearch(
            seriesId: existingId,
            seasonNumber: seasonNumber,
          );
        }
        return _markSubmitted(
          request,
          instance,
          remoteRequestId: '$existingId',
          progressPercent: 10,
          stage: 'submitted',
        );
      }

      final (rootFolder, profileId) = await _resolveArrDefaults(
        instance,
        request,
        client,
      );
      final tagIds = <int>[];
      for (final label in _mergeTags(instance, request)) {
        final id = await client.ensureTag(label);
        if (!tagIds.contains(id)) {
          tagIds.add(id);
        }
      }
      final added = await client.addSeries(
        tvdbId: tvdbId,
        title: request.title,
        rootFolderPath: rootFolder,
        qualityProfileId: profileId,
        seriesType: request.mediaType == MediaType.anime ? 'anime' : 'standard',
        monitoredSeasons: requestedSeasons,
        monitorMode: monitorMode,
        tags: tagIds,
      );
      return _markSubmitted(
        request,
        instance,
        remoteRequestId: '${added.id}',
        progressPercent: 10,
        stage: 'submitted',
      );
    } finally {
      client.close();
    }
  }

  Future<(String, int)> _resolveArrDefaults(
    ServiceInstanceRecord instance,
    MediaRequestRecord request,
    ArrV3Client client,
  ) async {
    final rawRootFolder = request.options['rootFolderPath'];
    final overrideRootFolder =
        rawRootFolder is String && rawRootFolder.trim().isNotEmpty
        ? rawRootFolder.trim()
        : null;
    final rootFolder =
        overrideRootFolder ??
        instance.defaultRootFolder ??
        (await client.getRootFolders()).firstOrNull?.path;

    int? overrideProfileId;
    final rawProfileId = request.options['qualityProfileId'];
    if (rawProfileId is int) {
      overrideProfileId = rawProfileId;
    } else if (rawProfileId is String && rawProfileId.trim().isNotEmpty) {
      overrideProfileId = int.tryParse(rawProfileId.trim());
      if (overrideProfileId == null) {
        throw ValidationError(
          '${instance.name} requires a numeric qualityProfileId.',
        );
      }
    }
    final profileId =
        overrideProfileId ??
        instance.defaultQualityProfileId ??
        (await client.getQualityProfiles()).firstOrNull?.id;
    if (rootFolder == null || profileId == null) {
      throw UpstreamError(
        '${instance.name} has no root folder or quality profile configured.',
      );
    }
    return (rootFolder, profileId);
  }

  MediaRequestRecord _markSubmitted(
    MediaRequestRecord request,
    ServiceInstanceRecord instance, {
    required String? remoteRequestId,
    required double progressPercent,
    required String stage,
  }) {
    return database.transitionIfAccepted(
          request.id,
          predicate: (current) => acceptsFulfillmentUpdate(
            current,
            RequestStatus.submitted,
            progressPercent,
          ),
          status: RequestStatus.submitted,
          fulfillmentInstanceId: instance.id,
          remoteRequestId: remoteRequestId,
          progressPercent: progressPercent,
          stage: stage,
          message: 'Queued in ${instance.name}.',
          clearError: true,
          now: _clock(),
        ) ??
        database.getMediaRequestById(request.id) ??
        request;
  }

  Future<MediaRequestRecord> _dispatchScryer(
    MediaRequestRecord request,
    ServiceInstanceRecord instance,
  ) async {
    final client = ScryerClient(
      baseUrl: instance.baseUrl,
      apiKey: instance.apiKey ?? '',
      httpClient: httpClient,
      redactor: redactor,
    );
    try {
      final facet = switch (request.mediaType) {
        MediaType.movie => 'movie',
        MediaType.anime => 'anime',
        _ => 'series',
      };
      final rawLibraryId = request.options['libraryId'];
      final instanceLibraryId = instance.extra['defaultScryerLibraryId'];
      final libraryId = rawLibraryId is String && rawLibraryId.trim().isNotEmpty
          ? rawLibraryId.trim()
          : (instanceLibraryId is String && instanceLibraryId.trim().isNotEmpty
                ? instanceLibraryId.trim()
                : null);
      final rawQualityProfileId = request.options['qualityProfileId'];
      final instanceQualityProfileId =
          instance.extra['defaultScryerQualityProfileId'];
      final qualityProfileId = rawQualityProfileId != null
          ? rawQualityProfileId.toString().trim()
          : (instanceQualityProfileId is String &&
                    instanceQualityProfileId.trim().isNotEmpty
                ? instanceQualityProfileId.trim()
                : null);
      final tags = _mergeTags(instance, request);
      final tvdbId = _extractStringExternalId(request.options, 'tvdbId');
      final tmdbId = request.providerId == 'tmdb'
          ? request.externalId
          : _extractStringExternalId(request.options, 'tmdbId');
      final imdbId = _extractStringExternalId(request.options, 'imdbId');
      final anilistId = request.providerId == 'anilist'
          ? request.externalId
          : _extractStringExternalId(request.options, 'anilistId');
      final requestedSeasons = _readRequestedSeasons(request.options);
      final rawMonitorType = request.options['monitorType'];
      final monitorType = rawMonitorType is String ? rawMonitorType : null;
      final scryerMonitorType = _mapScryerMonitorType(
        monitorType,
        hasSpecificSeasons: requestedSeasons != null,
      );
      final resolvedQualityProfileId =
          qualityProfileId != null && qualityProfileId.isNotEmpty
          ? qualityProfileId
          : null;
      final existing = await client.findTitleByExternalIds(
        anilistId: anilistId,
        tmdbId: tmdbId,
        tvdbId: tvdbId,
        imdbId: imdbId,
        facet: facet,
      );
      if (existing != null) {
        await client.updateTitleOptions(
          titleId: existing.id,
          qualityProfileId: resolvedQualityProfileId,
          monitorType: scryerMonitorType,
          seasonNumbers: requestedSeasons,
        );
        if (tags.isNotEmpty) {
          await client.addTagsToTitle(titleId: existing.id, tags: tags);
        }
        if (scryerMonitorType == 'ADVANCED' &&
            requestedSeasons != null &&
            requestedSeasons.isNotEmpty) {
          for (final seasonNumber in requestedSeasons) {
            await client.triggerAcquisitionSearch(
              titleId: existing.id,
              seasonNumber: seasonNumber,
            );
          }
        } else {
          await client.triggerAcquisitionSearch(titleId: existing.id);
        }
        return _markSubmitted(
          request,
          instance,
          remoteRequestId: normalizeOptionalText(existing.id),
          progressPercent: 15,
          stage: 'queued',
        );
      }
      final result = await client.addTitleAndQueueDownload(
        name: request.title,
        facet: facet,
        tvdbId: tvdbId,
        tmdbId: tmdbId,
        imdbId: imdbId,
        anilistId: anilistId,
        rootFolderPath: instance.defaultRootFolder,
        libraryId: libraryId,
        qualityProfileId: resolvedQualityProfileId,
        monitorType: scryerMonitorType,
        seasonNumbers: requestedSeasons,
        tags: tags,
      );
      return _markSubmitted(
        request,
        instance,
        remoteRequestId: normalizeOptionalText(result.titleId),
        progressPercent: 15,
        stage: 'queued',
      );
    } finally {
      client.close();
    }
  }

  /// A slow response or repeated callback cannot undo a newer job state.
  static bool acceptsFulfillmentUpdate(
    MediaRequestRecord current,
    RequestStatus next,
    double progress,
  ) {
    if (const {
      RequestStatus.cancelled,
      RequestStatus.denied,
      RequestStatus.failed,
      RequestStatus.available,
    }.contains(current.status)) {
      return false;
    }
    if (next == RequestStatus.pending &&
        current.status != RequestStatus.pending) {
      return false;
    }
    if (next == RequestStatus.approved &&
        (current.status == RequestStatus.submitted ||
            current.status == RequestStatus.downloading ||
            current.status == RequestStatus.processing)) {
      return false;
    }
    if (next == RequestStatus.submitted &&
        (current.status == RequestStatus.downloading ||
            current.status == RequestStatus.processing)) {
      return false;
    }
    if (next == RequestStatus.downloading &&
        current.status == RequestStatus.processing) {
      return false;
    }
    return next != current.status || progress >= current.progressPercent;
  }

  Future<MediaRequestRecord> _dispatchFulfillment(
    MediaRequestRecord request,
    ServiceInstanceRecord instance, {
    required String requesterUsername,
  }) async {
    final client = integrationService.createFulfillmentClient(instance);
    try {
      // Fulfillment services can send signed callbacks before POST returns.
      database.transitionIfAccepted(
        request.id,
        predicate: (current) =>
            current.status != RequestStatus.cancelled &&
            current.status != RequestStatus.denied &&
            current.status != RequestStatus.failed &&
            current.status != RequestStatus.available,
        fulfillmentInstanceId: instance.id,
        now: _clock(),
      );
      final outboundOptions = <String, Object?>{
        for (final key in _fulfillmentOptionAllowlist)
          if (request.options[key] != null) key: request.options[key],
      };
      final rawSourceUrl = request.options['sourceUrl'];
      final sourceUrl = rawSourceUrl is String && rawSourceUrl.isNotEmpty
          ? rawSourceUrl
          : null;
      final job = await client.createRequest(
        FulfillmentRequestPayload(
          externalId: request.externalId,
          providerId: request.providerId,
          sourceUrl: sourceUrl,
          title: request.title,
          isAdult: request.isAdult,
          translate: request.options['translate'] == true,
          requestedBy: requesterUsername,
          requestedByUserId: request.requestedByUserId,
          uniseerrRequestId: request.id,
          options: outboundOptions,
        ),
      );
      final nextStatus = parseFulfillmentStatus(job.status);
      final normalizedMessage = normalizeOptionalText(job.message);
      final normalizedError = normalizeOptionalText(job.error);
      return database.transitionIfAccepted(
            request.id,
            predicate: (current) =>
                acceptsFulfillmentUpdate(
                  current,
                  nextStatus,
                  job.progressPercent,
                ) &&
                (current.remoteRequestId == null ||
                    current.remoteRequestId == job.remoteRequestId),
            status: nextStatus,
            fulfillmentInstanceId: instance.id,
            remoteRequestId: normalizeOptionalText(job.remoteRequestId),
            progressPercent: job.progressPercent,
            stage: normalizeOptionalText(job.stage),
            message: normalizedMessage,
            clearMessage: normalizedMessage == null,
            error: normalizedError,
            now: _clock(),
          ) ??
          database.getMediaRequestById(request.id) ??
          request;
    } finally {
      client.close();
    }
  }

  Future<FulfillmentJobStatus?> _dispatchTranslationOnly(
    MediaRequestRecord request,
    ServiceInstanceRecord instance, {
    required String requesterUsername,
  }) async {
    switch (instance.kind) {
      case ServiceInstanceKind.radarr:
        final movieId = request.remoteRequestId != null
            ? int.tryParse(request.remoteRequestId!)
            : null;
        final tmdbId =
            (request.providerId == 'tmdb'
                ? int.tryParse(request.externalId)
                : null) ??
            _extractNumericExternalId(request.options, 'tmdbId');
        final client = RadarrClient(
          baseUrl: instance.baseUrl,
          apiKey: instance.apiKey ?? '',
          httpClient: httpClient,
          redactor: redactor,
        );
        try {
          await client.addTagToMovie(
            movieId: movieId,
            tmdbId: tmdbId,
            tagLabel: 'keigosub',
          );
          return null;
        } finally {
          client.close();
        }
      case ServiceInstanceKind.sonarr:
      case ServiceInstanceKind.whisparr:
        final seriesId = request.remoteRequestId != null
            ? int.tryParse(request.remoteRequestId!)
            : null;
        final tvdbId =
            _extractNumericExternalId(request.options, 'tvdbId') ??
            (request.providerId == 'tvdb'
                ? int.tryParse(request.externalId)
                : null);
        final client = SonarrClient(
          baseUrl: instance.baseUrl,
          apiKey: instance.apiKey ?? '',
          serviceName: instance.kind == ServiceInstanceKind.whisparr
              ? 'Whisparr'
              : 'Sonarr',
          httpClient: httpClient,
          redactor: redactor,
        );
        try {
          await client.addTagToSeries(
            seriesId: seriesId,
            tvdbId: tvdbId,
            tagLabel: 'keigosub',
          );
          return null;
        } finally {
          client.close();
        }
      case ServiceInstanceKind.scryer:
        final client = ScryerClient(
          baseUrl: instance.baseUrl,
          apiKey: instance.apiKey ?? '',
          httpClient: httpClient,
          redactor: redactor,
        );
        try {
          var titleId = normalizeOptionalText(request.remoteRequestId);
          if (titleId == null) {
            final facet = switch (request.mediaType) {
              MediaType.movie => 'movie',
              MediaType.anime => 'anime',
              _ => 'series',
            };
            final existing = await client.findTitleByExternalIds(
              anilistId: request.providerId == 'anilist'
                  ? request.externalId
                  : _extractStringExternalId(request.options, 'anilistId'),
              tmdbId: request.providerId == 'tmdb'
                  ? request.externalId
                  : _extractStringExternalId(request.options, 'tmdbId'),
              tvdbId: _extractStringExternalId(request.options, 'tvdbId'),
              imdbId: _extractStringExternalId(request.options, 'imdbId'),
              facet: facet,
            );
            titleId = existing?.id;
          }
          if (titleId == null || titleId.isEmpty) {
            throw const NotFoundError(
              'Scryer title was not found for translation.',
            );
          }
          await client.addTagToTitle(titleId: titleId, tag: 'keigosub');
          return null;
        } finally {
          client.close();
        }
      case ServiceInstanceKind.inkarr:
      case ServiceInstanceKind.phonarr:
        final client = integrationService.createFulfillmentClient(instance);
        try {
          final outboundOptions = <String, Object?>{
            for (final key in _fulfillmentOptionAllowlist)
              if (request.options[key] != null) key: request.options[key],
            'translateOnly': true,
            if (request.remoteRequestId != null &&
                request.remoteRequestId!.isNotEmpty)
              'targetRemoteRequestId': request.remoteRequestId,
          };
          final rawSourceUrl = request.options['sourceUrl'];
          final sourceUrl = rawSourceUrl is String && rawSourceUrl.isNotEmpty
              ? rawSourceUrl
              : null;
          return await client.createRequest(
            FulfillmentRequestPayload(
              externalId: request.externalId,
              providerId: request.providerId,
              sourceUrl: sourceUrl,
              title: request.title,
              isAdult: request.isAdult,
              translate: true,
              requestedBy: requesterUsername,
              requestedByUserId: request.requestedByUserId,
              uniseerrRequestId: request.id,
              options: outboundOptions,
            ),
          );
        } finally {
          client.close();
        }
      case ServiceInstanceKind.jellyfin:
      case ServiceInstanceKind.komga:
      case ServiceInstanceKind.shoko:
        throw ValidationError(
          'Read-only media server "${instance.kind.wireValue}" cannot accept translation requests.',
        );
    }
  }

  Map<String, Object?> _serializeRequest(
    MediaRequestRecord request, {
    bool includeAdminFields = false,
  }) {
    final requester = request.requestedByUserId != null
        ? database.getUserById(request.requestedByUserId!)
        : null;
    final instance = request.fulfillmentInstanceId != null
        ? database.getInstanceById(request.fulfillmentInstanceId!)
        : null;
    final serialized = PortalSerializers.mediaRequest(
      request,
      requestedByUsername: requester?.username,
      targetInstanceName: instance?.name,
    );
    final sourceUrl = request.options['sourceUrl'];
    if (sourceUrl is String && sourceUrl.isNotEmpty) {
      serialized['sourceUrl'] = sourceUrl;
    }
    serialized['translate'] = request.options['translate'] == true;
    if (includeAdminFields) {
      final targetInstanceId = request.options['targetInstanceId'];
      if (targetInstanceId is String && targetInstanceId.isNotEmpty) {
        serialized['targetInstanceId'] = targetInstanceId;
      }
      final rootFolderPath = request.options['rootFolderPath'];
      if (rootFolderPath is String && rootFolderPath.isNotEmpty) {
        serialized['rootFolderPath'] = rootFolderPath;
      }
      final qualityProfileId = request.options['qualityProfileId'];
      if (qualityProfileId is int ||
          (qualityProfileId is String && qualityProfileId.isNotEmpty)) {
        serialized['qualityProfileId'] = qualityProfileId;
      }
      final libraryId = request.options['libraryId'];
      if (libraryId is String && libraryId.isNotEmpty) {
        serialized['libraryId'] = libraryId;
      }
      final tags = _extractStringList(request.options['tags']);
      if (tags.isNotEmpty) {
        serialized['tags'] = tags;
      }
    }
    return serialized;
  }

  bool _resolveRequestAdult(
    MediaRequestRecord existing, {
    String? overrideTargetInstanceId,
  }) {
    if (existing.isAdult) {
      return true;
    }
    if (coverStore.isCanonicalMediaAdult(existing.mediaId)) {
      return true;
    }
    final rawCoverUrl = existing.options['coverUrl'];
    if (rawCoverUrl is String && coverStore.isCoverUrlAdult(rawCoverUrl)) {
      return true;
    }
    final rawOptionTarget = existing.options['targetInstanceId'];
    final optionTargetId = rawOptionTarget is String
        ? rawOptionTarget.trim()
        : null;
    for (final candidateId in <String?>[
      existing.fulfillmentInstanceId,
      optionTargetId,
      overrideTargetInstanceId?.trim(),
    ]) {
      if (candidateId != null &&
          candidateId.isNotEmpty &&
          (database.getInstanceById(candidateId)?.isAdult ?? false)) {
        return true;
      }
    }
    return false;
  }

  MediaRequestRecord _enforceRequestAdultPolicy(
    MediaRequestRecord existing, {
    required bool serverAllowAdult,
    required bool userAllowAdult,
    String? overrideTargetInstanceId,
  }) {
    final effectiveIsAdult = _resolveRequestAdult(
      existing,
      overrideTargetInstanceId: overrideTargetInstanceId,
    );
    var current = existing;
    if (effectiveIsAdult && !existing.isAdult) {
      database.ratchetRequestAdult(existing.id, now: _clock());
      coverStore.ratchetCanonicalMediaAdult(existing.mediaId);
      current = database.getMediaRequestById(existing.id) ?? existing;
    }
    if (!AdultPolicy.canView(
      isAdult: effectiveIsAdult,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    )) {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }
    return current;
  }

  static final RegExp _invalidCoverUrlPattern = RegExp(r'[\s\x00-\x1f\x7f]');

  static void _validateTargetInstance(
    ServiceInstanceRecord instance,
    MediaType mediaType,
  ) {
    if (instance.kind == ServiceInstanceKind.jellyfin ||
        instance.kind == ServiceInstanceKind.komga ||
        instance.kind == ServiceInstanceKind.shoko) {
      throw ValidationError(
        'Read-only media server "${instance.kind.wireValue}" cannot accept requests.',
      );
    }
    if (!instance.mediaTypes.contains(mediaType)) {
      throw ValidationError(
        'Service instance "${instance.id}" does not support media type "${mediaType.wireValue}".',
      );
    }
  }

  static void _validateCoverUrl(String? coverUrl) {
    if (coverUrl == null) {
      return;
    }
    const coverPrefix = '/api/v1/covers/';
    if (!coverUrl.startsWith(coverPrefix) ||
        coverUrl.length == coverPrefix.length ||
        coverUrl.contains('//') ||
        coverUrl.contains(r'\') ||
        coverUrl.contains('?') ||
        coverUrl.contains('#') ||
        _invalidCoverUrlPattern.hasMatch(coverUrl)) {
      throw const ValidationError(
        'Field "coverUrl" must be a relative /api/v1/covers/ path.',
      );
    }
    final suffix = coverUrl.substring(coverPrefix.length);
    final rawSegments = suffix.split('/');
    final decodedSegments = <String>[];
    for (final rawSegment in rawSegments) {
      if (rawSegment.isEmpty || rawSegment == '.' || rawSegment == '..') {
        throw const ValidationError(
          'Field "coverUrl" must be a relative /api/v1/covers/ path.',
        );
      }
      final String decoded;
      try {
        decoded = Uri.decodeComponent(rawSegment);
      } on ArgumentError {
        throw const ValidationError(
          'Field "coverUrl" must be a relative /api/v1/covers/ path.',
        );
      } on FormatException {
        throw const ValidationError(
          'Field "coverUrl" must be a relative /api/v1/covers/ path.',
        );
      }
      if (decoded.isEmpty ||
          decoded == '.' ||
          decoded == '..' ||
          decoded.contains(r'\') ||
          decoded.contains('?') ||
          decoded.contains('#') ||
          _invalidCoverUrlPattern.hasMatch(decoded)) {
        throw const ValidationError(
          'Field "coverUrl" must be a relative /api/v1/covers/ path.',
        );
      }
      decodedSegments.add(decoded);
    }
    if (rawSegments.first == 'token' || decodedSegments.first == 'token') {
      if (rawSegments.length != 2 || suffix.contains('%')) {
        throw const ValidationError(
          'Field "coverUrl" must be a relative /api/v1/covers/ path.',
        );
      }
    }
  }

  static Map<String, Object?> _mergeCapabilitiesState(
    Map<String, Object?> existing,
    Map<String, Object?> incoming,
  ) {
    if (existing.isEmpty) {
      return incoming;
    }
    if (incoming.isEmpty) {
      return existing;
    }
    final merged = <String, Object?>{...existing, ...incoming};
    final existingCaps = existing['capabilities'];
    final incomingCaps = incoming['capabilities'];
    if (existingCaps is Map && incomingCaps is Map) {
      merged['capabilities'] = <String, Object?>{
        for (final entry in existingCaps.entries)
          if (entry.key is String) entry.key as String: entry.value,
        for (final entry in incomingCaps.entries)
          if (entry.key is String) entry.key as String: entry.value,
      };
    } else if (existingCaps is Map && !incoming.containsKey('capabilities')) {
      merged['capabilities'] = existingCaps;
    }
    return merged;
  }

  static String? _parseSourceUrl(Map<String, Object?> payload) {
    final String fieldName;
    final Object? raw;
    if (payload.containsKey('sourceUrl') && payload['sourceUrl'] != null) {
      fieldName = 'sourceUrl';
      raw = payload['sourceUrl'];
    } else if (payload.containsKey('canonicalUrl') &&
        payload['canonicalUrl'] != null) {
      fieldName = 'canonicalUrl';
      raw = payload['canonicalUrl'];
    } else {
      return null;
    }
    if (raw is! String) {
      throw ValidationError('Field "$fieldName" must be a string.');
    }
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    final validated = validateStrictPublicHttpUrl(trimmed, httpsOnly: true);
    if (validated == null) {
      throw ValidationError(
        'Field "$fieldName" must be a valid public HTTPS URL.',
      );
    }
    return validated.toString();
  }

  static void _validateTranslationOptions(Map<String, Object?> options) {
    for (final langKey in const <String>['sourceLanguage', 'targetLanguage']) {
      if (!options.containsKey(langKey)) {
        continue;
      }
      final value = options[langKey];
      if (value == null) {
        options.remove(langKey);
      } else if (value is! String || value.trim().isEmpty) {
        throw ValidationError('Option "$langKey" must be a non-empty string.');
      } else {
        options[langKey] = value.trim();
      }
    }
    if (options.containsKey('lrcMode')) {
      final value = options['lrcMode'];
      if (value == null) {
        options.remove('lrcMode');
      } else if (value is! String || !_allowedLrcModes.contains(value.trim())) {
        throw const ValidationError(
          'Option "lrcMode" must be either "en-only" or "bilingual".',
        );
      } else {
        options['lrcMode'] = value.trim();
      }
    }
  }

  static int? _parseOptionalRequestedByUserId(Map<String, Object?> payload) {
    if (!payload.containsKey('requestedByUserId') ||
        payload['requestedByUserId'] == null) {
      return null;
    }
    final raw = payload['requestedByUserId'];
    final int? parsed;
    if (raw is int) {
      parsed = raw;
    } else if (raw is String && raw.trim().isNotEmpty) {
      parsed = int.tryParse(raw.trim());
    } else {
      parsed = null;
    }
    if (parsed == null || parsed <= 0) {
      throw const ValidationError(
        'Field "requestedByUserId" must be a positive integer.',
      );
    }
    return parsed;
  }

  static String? _parseOptionalNonBlankString(
    Map<String, Object?> payload,
    String key,
  ) {
    if (!payload.containsKey(key) || payload[key] == null) {
      return null;
    }
    final raw = payload[key];
    if (raw is! String || raw.trim().isEmpty) {
      throw ValidationError('Field "$key" must be a non-empty string.');
    }
    return raw.trim();
  }

  static Object? _parseOptionalQualityProfileId(
    Map<String, Object?> payload,
    String key,
  ) {
    if (!payload.containsKey(key) || payload[key] == null) {
      return null;
    }
    final raw = payload[key];
    if (raw is int) {
      if (raw <= 0) {
        throw ValidationError('Field "$key" must be a positive integer.');
      }
      return raw;
    }
    if (raw is String && raw.trim().isNotEmpty) {
      return raw.trim();
    }
    throw ValidationError(
      'Field "$key" must be an integer or non-empty string.',
    );
  }

  static List<String> _parseOptionalTags(
    Map<String, Object?> payload,
    String key,
  ) {
    if (!payload.containsKey(key) || payload[key] == null) {
      return const <String>[];
    }
    final raw = payload[key];
    if (raw is! List) {
      throw ValidationError('Field "$key" must be an array of strings.');
    }
    final result = <String>[];
    final seenLower = <String>{};
    for (final entry in raw) {
      if (entry is! String) {
        throw ValidationError('Field "$key" entries must be strings.');
      }
      final trimmed = entry.trim();
      if (trimmed.isEmpty) {
        continue;
      }
      if (seenLower.add(trimmed.toLowerCase())) {
        result.add(trimmed);
      }
    }
    return result;
  }

  static List<String> _extractStringList(Object? raw) {
    if (raw is! List) {
      return const <String>[];
    }
    return <String>[
      for (final entry in raw)
        if (entry is String && entry.trim().isNotEmpty) entry.trim(),
    ];
  }

  static List<String> _mergeTags(
    ServiceInstanceRecord instance,
    MediaRequestRecord request,
  ) {
    final result = <String>[];
    final seenLower = <String>{};
    void addAll(Iterable<String> labels) {
      for (final raw in labels) {
        final trimmed = raw.trim();
        if (trimmed.isEmpty) {
          continue;
        }
        if (seenLower.add(trimmed.toLowerCase())) {
          result.add(trimmed);
        }
      }
    }

    addAll(_extractStringList(instance.extra['defaultTags']));
    addAll(_extractStringList(request.options['tags']));
    if (request.options['translate'] == true) {
      addAll(const <String>['keigosub']);
    }
    return result;
  }

  static Map<String, Object?> _parseOptionalExternalIds(
    Map<String, Object?> payload,
  ) {
    if (!payload.containsKey('externalIds') || payload['externalIds'] == null) {
      return const <String, Object?>{};
    }
    final raw = payload['externalIds'];
    if (raw is! Map) {
      throw const ValidationError('Field "externalIds" must be an object.');
    }
    final result = <String, Object?>{};
    for (final entry in raw.entries) {
      if (entry.key is! String || !_allowedExternalIdKeys.contains(entry.key)) {
        continue;
      }
      final key = entry.key as String;
      final value = entry.value;
      if (value is int) {
        result[key] = value;
      } else if (value is String && value.trim().isNotEmpty) {
        result[key] = value.trim();
      }
    }
    return result;
  }

  static List<int>? _parseOptionalSeasons(Map<String, Object?> payload) {
    if (!payload.containsKey('seasons') || payload['seasons'] == null) {
      return null;
    }
    final raw = payload['seasons'];
    if (raw is String && raw.trim().toLowerCase() == 'all') {
      return null;
    }
    if (raw is! List) {
      throw const ValidationError(
        'Field "seasons" must be "all" or an array of non-negative integers.',
      );
    }
    final unique = <int>{};
    for (final entry in raw) {
      if (entry is! int || entry < 0) {
        throw const ValidationError(
          'Field "seasons" entries must be non-negative integers.',
        );
      }
      unique.add(entry);
    }
    return unique.toList()..sort();
  }

  static String? _parseOptionalMonitorType(Map<String, Object?> payload) {
    if (!payload.containsKey('monitorType') || payload['monitorType'] == null) {
      return null;
    }
    final raw = payload['monitorType'];
    if (raw is! String || !_allowedMonitorTypes.contains(raw.trim())) {
      throw const ValidationError(
        'Field "monitorType" must be one of: all, future, missing_and_future, specific_seasons.',
      );
    }
    return raw.trim();
  }

  static int? _extractNumericExternalId(
    Map<String, Object?> options,
    String key,
  ) {
    final nested = options['externalIds'];
    final raw = nested is Map && nested.containsKey(key)
        ? nested[key]
        : options[key];
    if (raw is int && raw > 0) {
      return raw;
    }
    if (raw is String) {
      final parsed = int.tryParse(raw.trim());
      if (parsed != null && parsed > 0) {
        return parsed;
      }
    }
    return null;
  }

  static String? _extractStringExternalId(
    Map<String, Object?> options,
    String key,
  ) {
    final nested = options['externalIds'];
    final raw = nested is Map && nested.containsKey(key)
        ? nested[key]
        : options[key];
    if (raw is int) {
      return '$raw';
    }
    if (raw is String && raw.trim().isNotEmpty) {
      return raw.trim();
    }
    return null;
  }

  static List<int>? _readRequestedSeasons(Map<String, Object?> options) {
    final raw = options['seasons'];
    if (raw is! List) {
      return null;
    }
    final unique = <int>{
      for (final entry in raw)
        if (entry is int && entry >= 0) entry,
    };
    if (unique.isEmpty) {
      return null;
    }
    return unique.toList()..sort();
  }

  static String? _mapSonarrMonitorMode(
    String? monitorType, {
    required bool hasSpecificSeasons,
  }) => switch (monitorType) {
    'all' => 'all',
    'future' => 'future',
    'missing_and_future' => 'missing',
    'specific_seasons' => 'none',
    _ => hasSpecificSeasons ? 'none' : null,
  };

  static String? _mapScryerMonitorType(
    String? monitorType, {
    required bool hasSpecificSeasons,
  }) => switch (monitorType) {
    'all' => 'ALL_EPISODES',
    'future' => 'FUTURE_EPISODES',
    'missing_and_future' => 'MISSING_AND_FUTURE_EPISODES',
    'specific_seasons' => 'ADVANCED',
    _ => hasSpecificSeasons ? 'ADVANCED' : null,
  };
}
