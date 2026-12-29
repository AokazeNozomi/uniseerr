import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/notification_client.dart';
import '../config/uniseerr_config.dart';
import '../domain/adult_policy.dart';
import '../domain/media_identity.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'blocklist_service.dart';
import 'cover_store.dart';
import 'integration_service.dart';
import 'notification_service.dart';
import 'override_rule_service.dart';
import 'portal_serializers.dart';
import 'request_dispatcher.dart';
import 'request_payload_parser.dart';
import 'request_reconciler.dart';

/// Coordinates media request CRUD, `AdultPolicy` gating, rolling quota
/// enforcement, approval/decline/cancellation, and delegates payload parsing,
/// outbound dispatch, reconciliation, and notifications to cohesive helpers.
class RequestService {
  RequestService({
    required this.database,
    required this.config,
    required this.integrationService,
    required this.coverStore,
    this.overrideRuleService,
    this.blocklistService,
    NotificationService? notificationService,
    this.httpClient,
    this.notificationHttpClient,
    SecretRedactor? redactor,
    Logger? logger,
    DateTime Function()? clock,
  }) : redactor = redactor ?? SecretRedactor(),
       _logger = logger ?? Logger('uniseerr.requests'),
       _clock = clock ?? DateTime.now {
    this.notificationService =
        notificationService ??
        NotificationService(
          database: database,
          httpClient: notificationHttpClient,
          redactor: this.redactor,
          logger: _logger,
          clock: _clock,
        );
    _dispatcher = RequestDispatcher(
      database: database,
      integrationService: integrationService,
      httpClient: httpClient,
      redactor: this.redactor,
      clock: _clock,
    );
    _reconciler = RequestReconciler(
      database: database,
      integrationService: integrationService,
      coverStore: coverStore,
      notificationService: this.notificationService,
      redactor: this.redactor,
      logger: _logger,
      clock: _clock,
    );
  }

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
  late final NotificationService notificationService;
  late final RequestDispatcher _dispatcher;
  late final RequestReconciler _reconciler;

  /// Maps Fulfillment Protocol v1 status strings to [RequestStatus].
  static RequestStatus parseFulfillmentStatus(String rawStatus) =>
      RequestReconciler.parseFulfillmentStatus(rawStatus);

  /// Ensures a slow response or repeated callback cannot regress a newer state.
  static bool acceptsFulfillmentUpdate(
    MediaRequestRecord current,
    RequestStatus next,
    double progress,
  ) => RequestReconciler.acceptsFulfillmentUpdate(current, next, progress);

  static const int defaultRequestsPageLimit = 100;
  static const int maxRequestsPageLimit = 200;
  static const List<RequestStatus> activeStatuses = <RequestStatus>[
    RequestStatus.approved,
    RequestStatus.submitted,
    RequestStatus.downloading,
    RequestStatus.processing,
  ];

  /// Lists a paginated slice of visible media requests enforcing [AdultPolicy]
  /// and RBAC ownership with batched user, instance, library, and adult lookups
  /// (zero N+1) and post-ratchet retry so pages do not shrink below [limit].
  Map<String, Object?> listRequests({
    required UserRecord viewer,
    required bool serverAllowAdult,
    String? statusRaw,
    RequestStatus? status,
    Iterable<RequestStatus>? statuses,
    String? query,
    int limit = defaultRequestsPageLimit,
    int offset = 0,
  }) {
    if (limit < 1 || limit > maxRequestsPageLimit) {
      throw const ValidationError(
        'Query parameter "limit" must be an integer between 1 and $maxRequestsPageLimit.',
      );
    }
    if (offset < 0) {
      throw const ValidationError(
        'Query parameter "offset" must be a non-negative integer.',
      );
    }
    RequestStatus? effectiveStatus = status;
    Iterable<RequestStatus>? effectiveStatuses = statuses;
    final trimmedStatus = statusRaw?.trim();
    if (trimmedStatus != null && trimmedStatus.isNotEmpty) {
      if (trimmedStatus.toLowerCase() == 'active') {
        effectiveStatus = null;
        effectiveStatuses = activeStatuses;
      } else {
        effectiveStatus = PortalSerializers.parseRequestStatusFilter(
          trimmedStatus,
        );
        effectiveStatuses = null;
      }
    }
    final effectiveAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: viewer.allowAdult,
    );
    final requestedByUserId = viewer.role == UserRole.admin ? null : viewer.id;
    final includeAdminFields = viewer.role == UserRole.admin;
    while (true) {
      final total = database.requests.countMediaRequests(
        allowAdult: effectiveAdult,
        requestedByUserId: requestedByUserId,
        status: effectiveStatus,
        statuses: effectiveStatuses,
        query: query,
      );
      final rows = database.requests.listMediaRequests(
        allowAdult: effectiveAdult,
        requestedByUserId: requestedByUserId,
        status: effectiveStatus,
        statuses: effectiveStatuses,
        query: query,
        limit: limit,
        offset: offset,
      );
      final mediaIds = rows.map((record) => record.mediaId).toSet();
      final usersById = database.users.getUsersByIds(
        rows.map((record) => record.requestedByUserId).whereType<int>(),
      );
      final instanceIds = <String>{
        for (final record in rows) ...<String>[
          if (record.fulfillmentInstanceId != null &&
              record.fulfillmentInstanceId!.isNotEmpty)
            record.fulfillmentInstanceId!,
          if (record.options['targetInstanceId'] case final String targetId
              when targetId.trim().isNotEmpty)
            targetId.trim(),
        ],
        ...coverStore.instanceIdsForMediaIds(mediaIds),
      };
      final instancesById = database.instances.getInstancesByIds(instanceIds);
      final libraryById = database.library.getLibraryItemsByIds(mediaIds);
      final adultRequestIds = database.requests.findAdultRequestMediaIds(
        mediaIds,
      );

      final visible = <Map<String, Object?>>[];
      var ratchetedAny = false;
      for (final record in rows) {
        final effectiveIsAdult = _reconciler.resolveRequestAdult(
          record,
          instancesById: instancesById,
          libraryById: libraryById,
          adultRequestIds: adultRequestIds,
        );
        if (effectiveIsAdult && !record.isAdult) {
          database.requests.ratchetRequestAdult(record.id, now: _clock());
          coverStore.ratchetCanonicalMediaAdult(record.mediaId);
          ratchetedAny = true;
        }
        if (!AdultPolicy.canView(
          isAdult: effectiveIsAdult,
          serverAllowAdult: serverAllowAdult,
          userAllowAdult: viewer.allowAdult,
        )) {
          continue;
        }
        final serialized = _serializeRequest(
          record,
          includeAdminFields: includeAdminFields,
          usersById: usersById,
          instancesById: instancesById,
        );
        serialized['isAdult'] = effectiveIsAdult;
        visible.add(serialized);
      }
      if (!effectiveAdult && ratchetedAny) {
        continue;
      }
      return <String, Object?>{
        'items': visible,
        'total': total,
        'limit': limit,
        'offset': offset,
        'hasMore': (offset + rows.length) < total,
      };
    }
  }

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
    final matching = database.instances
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
          final defaultTags = RequestPayloadParser.extractStringList(
            instance.extra['defaultTags'],
          );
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
  /// override rules, and auto-approval dispatch rules.
  Future<Map<String, Object?>> createRequest({
    required UserRecord requester,
    required bool serverAllowAdult,
    required Map<String, Object?> payload,
  }) async {
    final input = RequestPayloadParser.parseCreateRequest(payload);
    if (input.hasAdminRoutingOverride && requester.role != UserRole.admin) {
      throw const ForbiddenError(
        'Only administrators can specify custom routing options.',
      );
    }
    if (input.requestedByUserId != null && requester.role != UserRole.admin) {
      throw const ForbiddenError(
        'Only administrators can create requests on behalf of another user.',
      );
    }
    UserRecord effectiveRequester = requester;
    if (input.requestedByUserId != null) {
      final targetUser = database.users.getUserById(input.requestedByUserId!);
      if (targetUser == null) {
        throw NotFoundError(
          'Target user ${input.requestedByUserId} was not found.',
        );
      }
      if (!targetUser.isActive) {
        throw ValidationError(
          'Target user "${targetUser.username}" is disabled.',
        );
      }
      effectiveRequester = targetUser;
    }

    ServiceInstanceRecord? targetInstance;
    if (input.targetInstanceId != null) {
      targetInstance = database.instances.getInstanceById(
        input.targetInstanceId!,
      );
      if (targetInstance == null || !targetInstance.enabled) {
        throw NotFoundError(
          'Service instance "${input.targetInstanceId}" was not found or is disabled.',
        );
      }
    }

    final isAdult =
        input.rawIsAdult ||
        coverStore.isCanonicalMediaAdult(input.mediaId) ||
        coverStore.isCoverUrlAdult(input.coverUrl) ||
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
    if (!enabledDomains.contains(input.mediaId.mediaType)) {
      throw ForbiddenError(
        'Media domain "${input.mediaId.mediaType.wireValue}" is currently disabled.',
        code: 'domain_disabled',
      );
    }
    if (blocklistService?.isBlocklisted(input.mediaId) == true) {
      throw const ForbiddenError(
        'This title is blocklisted and cannot be requested.',
        code: 'title_blocklisted',
      );
    }
    if (targetInstance != null) {
      RequestDispatcher.validateTargetInstance(
        targetInstance,
        input.mediaId.mediaType,
      );
    }

    var effectiveTargetInstanceId = input.targetInstanceId;
    var effectiveRootFolderPath = input.rootFolderPath;
    var effectiveQualityProfileId = input.qualityProfileId;
    var effectiveTags = input.tags;
    var effectiveTranslate = input.translate;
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
      mediaType: input.mediaId.mediaType,
      providerId: input.mediaId.providerId,
      genres: input.genres,
      languages: input.languages,
      userId: effectiveRequester.id,
      isAdult: effectiveIsAdult,
      is4k: input.is4k,
      allowAdult: requesterAllowAdult && effectiveRequesterAllowAdult,
    );
    if (matchedRule != null) {
      if (effectiveTargetInstanceId == null &&
          matchedRule.targetInstanceId != null) {
        final ruleInstance = database.instances.getInstanceById(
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
        RequestDispatcher.validateTargetInstance(
          ruleInstance,
          input.mediaId.mediaType,
        );
        effectiveTargetInstanceId = ruleInstance.id;
        if (ruleInstance.isAdult) {
          effectiveIsAdult = true;
        }
      }
      effectiveRootFolderPath ??= matchedRule.rootFolderPath;
      effectiveQualityProfileId ??= matchedRule.qualityProfileId;
      if (effectiveTags.isEmpty && matchedRule.tags.isNotEmpty) {
        effectiveTags = matchedRule.tags;
      }
      if (!input.hasExplicitTranslate && matchedRule.translate != null) {
        effectiveTranslate = matchedRule.translate!;
      }
    }

    final options = <String, Object?>{
      ...input.sanitizedOptions,
      'coverUrl': ?input.coverUrl,
      'note': ?input.note,
      'targetInstanceId': ?effectiveTargetInstanceId,
      'sourceUrl': ?input.sourceUrl,
      'translate': effectiveTranslate,
      'is4k': input.is4k,
      'rootFolderPath': ?effectiveRootFolderPath,
      'qualityProfileId': ?effectiveQualityProfileId,
      'libraryId': ?input.libraryId,
      if (effectiveTags.isNotEmpty) 'tags': effectiveTags,
      if (input.externalIds.isNotEmpty) 'externalIds': input.externalIds,
      'seasons': ?input.seasons,
      'monitorType': ?input.monitorType,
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

    var record = database.requests.createMediaRequestWithQuota(
      mediaId: input.mediaId,
      title: input.title,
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
      database.library.ratchetLibraryItemAdult(input.mediaId, now: now);
    }

    if (shouldAutoApprove) {
      record = await _dispatcher.dispatchRequest(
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
              'Approved for ${effectiveRequester.username} (${input.mediaId.mediaType.wireValue}); awaiting fulfillment instance.',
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
              'Requested by ${effectiveRequester.username} (${input.mediaId.mediaType.wireValue}).',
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
  Future<Map<String, Object?>> requestTranslationForExisting({
    required UserRecord actor,
    required bool serverAllowAdult,
    required int requestId,
  }) async {
    final existing = database.requests.getMediaRequestById(requestId);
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
    final ratcheted = _reconciler.enforceRequestAdultPolicy(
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
      final updated = database.requests.transitionIfAccepted(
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
        final latest = database.requests.getMediaRequestById(ratcheted.id);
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

    final instance = _dispatcher.selectDispatchInstance(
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
    final claimed = database.requests.transitionIfAccepted(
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
      final latest = database.requests.getMediaRequestById(ratcheted.id);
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
        ? database.users.getUserById(claimed.requestedByUserId!)
        : null;
    try {
      await _dispatcher.dispatchTranslationOnly(
        claimed,
        instance,
        requesterUsername: requester?.username ?? actor.username,
      );
    } catch (_) {
      database.requests.transitionIfAccepted(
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
        database.requests.transitionIfAccepted(
          claimed.id,
          predicate: (current) => current.fulfillmentInstanceId == null,
          fulfillmentInstanceId: instance.id,
          optionsTransform: (current) =>
              <String, Object?>{...current.options, 'translate': true}
                ..remove('_translationDispatching'),
          now: _clock(),
        ) ??
        database.requests.transitionIfAccepted(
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

  /// Creates a translation-only request for an already-available title.
  Future<Map<String, Object?>> createTranslationRequest({
    required UserRecord requester,
    required bool serverAllowAdult,
    required Map<String, Object?> payload,
  }) async {
    final input = RequestPayloadParser.parseCreateTranslationRequest(payload);
    if (input.targetInstanceId != null && requester.role != UserRole.admin) {
      throw const ForbiddenError(
        'Only administrators can specify custom routing options.',
      );
    }
    ServiceInstanceRecord? targetInstance;
    if (input.targetInstanceId != null) {
      targetInstance = database.instances.getInstanceById(
        input.targetInstanceId!,
      );
      if (targetInstance == null || !targetInstance.enabled) {
        throw NotFoundError(
          'Service instance "${input.targetInstanceId}" was not found or is disabled.',
        );
      }
    }

    final isAdult =
        input.rawIsAdult ||
        coverStore.isCanonicalMediaAdult(input.mediaId) ||
        coverStore.isCoverUrlAdult(input.coverUrl) ||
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
    if (!enabledDomains.contains(input.mediaId.mediaType)) {
      throw ForbiddenError(
        'Media domain "${input.mediaId.mediaType.wireValue}" is currently disabled.',
        code: 'domain_disabled',
      );
    }
    if (targetInstance != null) {
      RequestDispatcher.validateTargetInstance(
        targetInstance,
        input.mediaId.mediaType,
      );
    }

    final options = <String, Object?>{
      ...input.sanitizedOptions,
      'coverUrl': ?input.coverUrl,
      'note': ?input.note,
      'targetInstanceId': ?input.targetInstanceId,
      'sourceUrl': ?input.sourceUrl,
      'translate': true,
      'translateOnly': true,
      'is4k': input.is4k,
      if (input.externalIds.isNotEmpty) 'externalIds': input.externalIds,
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

    var record = database.requests.createMediaRequestWithQuota(
      mediaId: input.mediaId,
      title: input.title,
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
      fulfillmentInstanceId: input.targetInstanceId,
      stage: shouldAutoApprove ? 'approved' : 'pending_approval',
      options: options,
      now: now,
    );
    if (record.isAdult) {
      database.library.ratchetLibraryItemAdult(input.mediaId, now: now);
    }

    if (shouldAutoApprove) {
      record = await _dispatcher.dispatchRequest(
        record,
        requesterUsername: requester.username,
        requestedInstanceId: input.targetInstanceId,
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
              'KeigoSub translation requested by ${requester.username} (${input.mediaId.mediaType.wireValue}).',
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
              'Requested by ${requester.username} (${input.mediaId.mediaType.wireValue}).',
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
  Map<String, Object?> updateRequest({
    required UserRecord admin,
    required bool serverAllowAdult,
    required int requestId,
    required Map<String, Object?> payload,
  }) {
    if (admin.role != UserRole.admin) {
      throw const ForbiddenError('Administrator privileges required.');
    }
    final existing = database.requests.getMediaRequestById(requestId);
    if (existing == null) {
      throw NotFoundError('Media request $requestId was not found.');
    }
    final ratcheted = _reconciler.enforceRequestAdultPolicy(
      existing,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: admin.allowAdult,
    );
    bool isEditable(MediaRequestRecord record) =>
        record.status == RequestStatus.pending ||
        (record.status == RequestStatus.approved &&
            record.fulfillmentInstanceId == null &&
            record.stage != 'dispatching');
    if (!isEditable(ratcheted)) {
      throw ConflictError(
        'Only pending or unassigned approved requests can be edited (current status: ${ratcheted.status.wireValue}).',
      );
    }

    final input = RequestPayloadParser.parseUpdateRequest(payload);
    var shouldRatchetAdult = false;
    if (input.hasTargetInstanceId && input.targetInstanceId != null) {
      final targetInstance = database.instances.getInstanceById(
        input.targetInstanceId!,
      );
      if (targetInstance == null || !targetInstance.enabled) {
        throw NotFoundError(
          'Service instance "${input.targetInstanceId}" was not found or is disabled.',
        );
      }
      RequestDispatcher.validateTargetInstance(
        targetInstance,
        ratcheted.mediaType,
      );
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
        shouldRatchetAdult = true;
      }
    }

    final updated = database.requests.transitionIfAccepted(
      ratcheted.id,
      predicate: isEditable,
      ratchetAdult: shouldRatchetAdult,
      optionsTransform: (current) {
        final next = Map<String, Object?>.from(current.options);
        for (final key in input.optionRemovals) {
          next.remove(key);
        }
        next.addAll(input.optionUpdates);
        return next;
      },
      now: _clock(),
    );
    if (updated == null) {
      final latest = database.requests.getMediaRequestById(ratcheted.id);
      if (latest == null) {
        throw NotFoundError('Media request ${ratcheted.id} was not found.');
      }
      throw ConflictError(
        'Only pending or unassigned approved requests can be edited (current status: ${latest.status.wireValue}).',
      );
    }
    if (updated.isAdult && !ratcheted.isAdult) {
      coverStore.ratchetCanonicalMediaAdult(updated.mediaId);
    }
    return _serializeRequest(updated, includeAdminFields: true);
  }

  /// Deletes a terminal media request while preserving rolling quota history.
  void deleteRequest({
    required UserRecord admin,
    required bool serverAllowAdult,
    required int requestId,
  }) {
    if (admin.role != UserRole.admin) {
      throw const ForbiddenError('Administrator privileges required.');
    }
    final existing = database.requests.getMediaRequestById(requestId);
    if (existing == null) {
      throw NotFoundError('Media request $requestId was not found.');
    }
    final ratcheted = _reconciler.enforceRequestAdultPolicy(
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

  /// Approves a pending request and dispatches it to a matching instance.
  Future<Map<String, Object?>> approveRequest({
    required UserRecord admin,
    required bool serverAllowAdult,
    required int requestId,
    String? targetInstanceId,
  }) async {
    if (admin.role != UserRole.admin) {
      throw const ForbiddenError('Administrator privileges required.');
    }
    final existing = database.requests.getMediaRequestById(requestId);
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
    final existingIsAdult = _reconciler.resolveRequestAdult(existing);
    if (!AdultPolicy.canView(
      isAdult: existingIsAdult,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: admin.allowAdult,
    )) {
      if (!existing.isAdult) {
        database.requests.ratchetRequestAdult(existing.id, now: _clock());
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
      resolvedTargetInstance = database.instances.getInstanceById(
        resolvedTargetInstanceId,
      );
      if (resolvedTargetInstance == null || !resolvedTargetInstance.enabled) {
        throw NotFoundError(
          'Service instance "$resolvedTargetInstanceId" was not found or is disabled.',
        );
      }
      RequestDispatcher.validateTargetInstance(
        resolvedTargetInstance,
        existing.mediaType,
      );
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
      database.requests.ratchetRequestAdult(existing.id, now: _clock());
      coverStore.ratchetCanonicalMediaAdult(existing.mediaId);
    }
    var updated = database.requests.approvePendingMediaRequest(
      requestId,
      now: _clock(),
    );
    final requester = existing.requestedByUserId != null
        ? database.users.getUserById(existing.requestedByUserId!)
        : null;
    updated = await _dispatcher.dispatchRequest(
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
  /// matching acquisition instance.
  Future<Map<String, Object?>> dispatchRequest({
    required UserRecord admin,
    required bool serverAllowAdult,
    required int requestId,
    Map<String, Object?> payload = const <String, Object?>{},
  }) async {
    if (admin.role != UserRole.admin) {
      throw const ForbiddenError('Administrator privileges required.');
    }
    final existing = database.requests.getMediaRequestById(requestId);
    if (existing == null) {
      throw NotFoundError('Media request $requestId was not found.');
    }
    final ratcheted = _reconciler.enforceRequestAdultPolicy(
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

    final input = RequestPayloadParser.parseDispatchRequest(payload);
    if (input.targetInstanceId != null) {
      final validatedTarget = database.instances.getInstanceById(
        input.targetInstanceId!,
      );
      if (validatedTarget == null || !validatedTarget.enabled) {
        throw NotFoundError(
          'Service instance "${input.targetInstanceId}" was not found or is disabled.',
        );
      }
      RequestDispatcher.validateTargetInstance(
        validatedTarget,
        ratcheted.mediaType,
      );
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
      if (input.targetInstanceId != null) {
        nextOptions['targetInstanceId'] = input.targetInstanceId;
      }
      if (input.rootFolderPath != null) {
        nextOptions['rootFolderPath'] = input.rootFolderPath;
      }
      if (input.qualityProfileId != null) {
        nextOptions['qualityProfileId'] = input.qualityProfileId;
      }
      if (input.libraryId != null) {
        nextOptions['libraryId'] = input.libraryId;
      }
      if (input.hasTags) {
        if (input.tags.isEmpty) {
          nextOptions.remove('tags');
        } else {
          nextOptions['tags'] = input.tags;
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
      options: candidateOptions,
      createdAt: ratcheted.createdAt,
      updatedAt: ratcheted.updatedAt,
    );

    final effectiveTargetId =
        input.targetInstanceId ??
        (candidateOptions['targetInstanceId'] is String
            ? (candidateOptions['targetInstanceId'] as String).trim()
            : null);
    final selected = _dispatcher.selectDispatchInstance(
      candidate,
      requestedInstanceId:
          effectiveTargetId != null && effectiveTargetId.isNotEmpty
          ? effectiveTargetId
          : null,
    );
    if (selected == null) {
      database.requests.transitionIfAccepted(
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

    final claimed = database.requests.transitionIfAccepted(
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
        ? database.users.getUserById(claimed.requestedByUserId!)
        : null;
    final MediaRequestRecord updated;
    try {
      updated = await _dispatcher.dispatchRequest(
        claimed,
        requesterUsername: requester?.username ?? admin.username,
        requestedInstanceId: selected.id,
      );
    } catch (_) {
      database.requests.transitionIfAccepted(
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

  /// Declines a pending request.
  Future<Map<String, Object?>> declineRequest({
    required UserRecord admin,
    required bool serverAllowAdult,
    required int requestId,
  }) async {
    if (admin.role != UserRole.admin) {
      throw const ForbiddenError('Administrator privileges required.');
    }
    final existing = database.requests.getMediaRequestById(requestId);
    if (existing == null) {
      throw NotFoundError('Media request $requestId was not found.');
    }
    final ratcheted = _reconciler.enforceRequestAdultPolicy(
      existing,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: admin.allowAdult,
    );
    final updated = database.requests.transitionIfAccepted(
      requestId,
      predicate: (current) => current.status == RequestStatus.pending,
      status: RequestStatus.denied,
      stage: 'declined',
      clearMessage: true,
      clearError: true,
      now: _clock(),
    );
    if (updated == null) {
      final latest = database.requests.getMediaRequestById(requestId);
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
        isAdult: ratcheted.isAdult,
        mediaType: updated.mediaType,
        timestamp: _clock(),
      ),
    );
    return _serializeRequest(updated, includeAdminFields: true);
  }

  /// Cancels a request. Idempotent on `cancelled`.
  Future<Map<String, Object?>> cancelRequest({
    required UserRecord actor,
    required bool serverAllowAdult,
    required int requestId,
  }) async {
    final existing = database.requests.getMediaRequestById(requestId);
    if (existing == null) {
      throw NotFoundError('Media request $requestId was not found.');
    }
    if (actor.role != UserRole.admin &&
        existing.requestedByUserId != actor.id) {
      throw const ForbiddenError('You can only cancel your own requests.');
    }
    final ratcheted = _reconciler.enforceRequestAdultPolicy(
      existing,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: actor.allowAdult,
    );
    final isAdmin = actor.role == UserRole.admin;
    if (ratcheted.status == RequestStatus.cancelled) {
      return _serializeRequest(ratcheted, includeAdminFields: isAdmin);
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
      final instance = database.instances.getInstanceById(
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

    final updated = database.requests.transitionIfAccepted(
      requestId,
      predicate: (current) =>
          current.status != RequestStatus.cancelled &&
          current.status != RequestStatus.available &&
          current.status != RequestStatus.denied &&
          current.status != RequestStatus.failed,
      status: RequestStatus.cancelled,
      stage: 'cancelled',
      clearMessage: true,
      clearError: true,
      now: _clock(),
    );
    if (updated == null) {
      final latest = database.requests.getMediaRequestById(requestId);
      if (latest == null) {
        throw NotFoundError('Media request $requestId was not found.');
      }
      if (latest.status == RequestStatus.cancelled) {
        return _serializeRequest(latest, includeAdminFields: isAdmin);
      }
      throw ConflictError(
        'Cannot cancel request in terminal status "${PortalSerializers.requestStatusForClient(latest.status)}".',
      );
    }
    return _serializeRequest(updated, includeAdminFields: isAdmin);
  }

  /// Applies a monotonic fulfillment status update.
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
  }) => _reconciler.applyFulfillmentStatusUpdate(
    target: target,
    instance: instance,
    rawStatus: rawStatus,
    progressPercent: progressPercent,
    remoteRequestId: remoteRequestId,
    stage: stage,
    message: message,
    clearMessage: clearMessage,
    error: error,
    eventIsAdult: eventIsAdult,
    allowLibraryPromotion: allowLibraryPromotion,
    libraryExternalId: libraryExternalId,
    libraryCanonicalIds: libraryCanonicalIds,
    librarySubtitle: librarySubtitle,
    libraryPlaybackUrl: libraryPlaybackUrl,
    libraryCoverRef: libraryCoverRef,
    libraryCapabilitiesState: libraryCapabilitiesState,
  );

  /// Polls active Fulfillment requests and reconciles active `*arr`/Scryer
  /// requests against confirmed library ownership.
  Future<Map<String, Object?>> pollActiveRequests() =>
      _reconciler.pollActiveRequests();

  /// Sends a notification event strictly isolating SFW and adult webhook
  /// destinations via [NotificationService].
  Future<void> sendNotification(NotificationEvent event) =>
      notificationService.send(event);

  Map<String, Object?> _serializeRequest(
    MediaRequestRecord request, {
    bool includeAdminFields = false,
    Map<int, UserRecord>? usersById,
    Map<String, ServiceInstanceRecord>? instancesById,
  }) {
    final requester = request.requestedByUserId == null
        ? null
        : (usersById != null
              ? usersById[request.requestedByUserId!]
              : database.users.getUserById(request.requestedByUserId!));
    final instance = request.fulfillmentInstanceId == null
        ? null
        : (instancesById != null
              ? instancesById[request.fulfillmentInstanceId!]
              : database.instances.getInstanceById(
                  request.fulfillmentInstanceId!,
                ));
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
      final tags = RequestPayloadParser.extractStringList(
        request.options['tags'],
      );
      if (tags.isNotEmpty) {
        serialized['tags'] = tags;
      }
    }
    return serialized;
  }
}
