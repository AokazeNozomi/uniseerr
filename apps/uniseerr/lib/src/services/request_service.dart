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
import 'cover_store.dart';
import 'integration_service.dart';
import 'library_sync_service.dart';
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
      final serialized = _serializeRequest(current);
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
  };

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

    final mediaId = CanonicalMediaId(
      mediaType: mediaType,
      providerId: providerId,
      externalId: externalId,
    );

    final releaseOverride = _parseReleaseOverride(payload);
    final rawTargetInstanceId = PortalSerializers.optionalString(
      payload,
      'targetInstanceId',
    );
    final overrideInstanceId = releaseOverride?['instanceId'];
    final requestedInstanceId =
        rawTargetInstanceId ??
        (overrideInstanceId is String && overrideInstanceId.trim().isNotEmpty
            ? overrideInstanceId.trim()
            : null);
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
    final note = PortalSerializers.optionalString(payload, 'note');
    final releaseId = PortalSerializers.optionalString(payload, 'releaseId');
    final options = <String, Object?>{
      ...sanitizedOptions,
      'coverUrl': ?coverUrl,
      'note': ?note,
      'targetInstanceId': ?requestedInstanceId,
      'releaseId': ?releaseId,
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
      releaseOverride: releaseOverride,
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
          title: 'Request failed: ${record.title}',
          message:
              record.error ??
              'Failed to dispatch request by ${requester.username}.',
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
              'Approved for ${requester.username} (${mediaType.wireValue}); awaiting fulfillment instance.',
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
              'Requested by ${requester.username} (${mediaType.wireValue}).',
          isAdult: record.isAdult,
          mediaType: record.mediaType,
          timestamp: _clock(),
        ),
      );
    }

    return _serializeRequest(record);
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
    return _serializeRequest(updated);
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

    if (nextStatus == RequestStatus.available && libraryMediaId != null) {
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

    if (nextStatus == RequestStatus.available ||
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
      FulfillmentSystemStatus? systemStatus;
      var fetchedSystemStatus = false;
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
              final nextStatus = parseFulfillmentStatus(job.status);
              var libraryIsAdult = false;
              Map<String, String>? libraryCanonicalIds;
              String? librarySubtitle;
              Map<String, Object?>? libraryCapabilities;
              final libExternalId = normalizeOptionalText(
                job.libraryExternalId,
              );
              if (nextStatus == RequestStatus.available &&
                  libExternalId != null) {
                final existingLibraryItem = database.getLibraryItem(
                  CanonicalMediaId(
                    mediaType: target.mediaType,
                    providerId: target.providerId,
                    externalId: libExternalId,
                  ),
                );
                final alreadyAdult =
                    _resolveRequestAdult(
                      target,
                      overrideTargetInstanceId: instance.id,
                    ) ||
                    (existingLibraryItem?.isAdult ?? false);
                if (!fetchedSystemStatus) {
                  fetchedSystemStatus = true;
                  try {
                    systemStatus = await client.getSystemStatus();
                  } on Object catch (error) {
                    _logger.fine(
                      'Best-effort system status fetch failed after poll '
                      'completion for instance=${instance.id}: '
                      '${redactor.redactString(error.toString())}',
                    );
                  }
                }
                try {
                  final libItem = await client.getLibraryItem(
                    libExternalId,
                    providerId: target.providerId,
                  );
                  libraryIsAdult = libItem.isAdult;
                  libraryCanonicalIds = libItem.canonicalIds;
                  librarySubtitle = libItem.subtitle;
                  libraryCapabilities =
                      LibrarySyncService.mergeDerivedCapabilities(
                        instance.kind,
                        libItem.capabilitiesState,
                        systemStatus,
                        existingCapabilitiesState:
                            existingLibraryItem != null &&
                                existingLibraryItem.instanceId == instance.id
                            ? existingLibraryItem.capabilitiesState
                            : null,
                      );
                } on Object catch (error) {
                  if (!alreadyAdult) {
                    errorCount += 1;
                    _logger.warning(
                      'Deferring completion for request=${target.id} because '
                      'library item fetch failed and adult status cannot be '
                      'verified: ${redactor.redactString(error.toString())}',
                    );
                    continue;
                  }
                  _logger.fine(
                    'Best-effort library fetch failed after poll completion '
                    'for request=${target.id}: '
                    '${redactor.redactString(error.toString())}',
                  );
                }
              }
              final outcome = await applyFulfillmentStatusUpdate(
                target: target,
                instance: instance,
                rawStatus: job.status,
                progressPercent: job.progressPercent,
                remoteRequestId: job.remoteRequestId,
                stage: job.stage,
                message: job.message,
                error: job.error,
                eventIsAdult: libraryIsAdult,
                libraryExternalId: libExternalId,
                libraryCanonicalIds: libraryCanonicalIds,
                librarySubtitle: librarySubtitle,
                libraryCapabilitiesState: libraryCapabilities,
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

    switch (request.mediaType) {
      case MediaType.movie:
        return integrationService.selectPreferredInstance(
              ServiceInstanceKind.radarr,
              isAdult: request.isAdult,
            ) ??
            integrationService.selectPreferredInstance(
              ServiceInstanceKind.scryer,
              isAdult: request.isAdult,
            );
      case MediaType.tv:
        if (request.isAdult) {
          return integrationService.selectPreferredInstance(
                ServiceInstanceKind.whisparr,
                isAdult: true,
              ) ??
              integrationService.selectPreferredInstance(
                ServiceInstanceKind.sonarr,
                isAdult: true,
              ) ??
              integrationService.selectPreferredInstance(
                ServiceInstanceKind.scryer,
                isAdult: true,
              );
        }
        return integrationService.selectPreferredInstance(
              ServiceInstanceKind.sonarr,
              isAdult: false,
            ) ??
            integrationService.selectPreferredInstance(
              ServiceInstanceKind.scryer,
              isAdult: false,
            );
      case MediaType.anime:
        return integrationService.selectPreferredInstance(
              ServiceInstanceKind.scryer,
              isAdult: request.isAdult,
            ) ??
            integrationService.selectPreferredInstance(
              ServiceInstanceKind.sonarr,
              isAdult: request.isAdult,
            );
      case MediaType.manga:
        return integrationService.selectPreferredInstance(
          ServiceInstanceKind.inkarr,
          isAdult: request.isAdult,
        );
      case MediaType.audio:
        return integrationService.selectPreferredInstance(
          ServiceInstanceKind.phonarr,
          isAdult: request.isAdult,
        );
    }
  }

  Future<MediaRequestRecord> _dispatchRadarr(
    MediaRequestRecord request,
    ServiceInstanceRecord instance,
  ) async {
    final tmdbId =
        int.tryParse(request.externalId) ??
        (request.options['tmdbId'] is int
            ? request.options['tmdbId'] as int
            : null);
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
        client,
      );
      final added = await client.addMovie(
        tmdbId: tmdbId,
        title: request.title,
        rootFolderPath: rootFolder,
        qualityProfileId: profileId,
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
        (request.options['tvdbId'] is int
            ? request.options['tvdbId'] as int
            : null) ??
        int.tryParse(request.externalId);
    if (tvdbId == null) {
      throw const ValidationError(
        'Sonarr dispatch requires a numeric tvdbId or externalId.',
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
      final (rootFolder, profileId) = await _resolveArrDefaults(
        instance,
        client,
      );
      final added = await client.addSeries(
        tvdbId: tvdbId,
        title: request.title,
        rootFolderPath: rootFolder,
        qualityProfileId: profileId,
        seriesType: request.mediaType == MediaType.anime ? 'anime' : 'standard',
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
    ArrV3Client client,
  ) async {
    final rootFolder =
        instance.defaultRootFolder ??
        (await client.getRootFolders()).firstOrNull?.path;
    final profileId =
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
      final result = await client.addTitleAndQueueDownload(
        name: request.title,
        facet: facet,
        tvdbId: request.options['tvdbId']?.toString(),
        tmdbId: request.providerId == 'tmdb'
            ? request.externalId
            : request.options['tmdbId']?.toString(),
        anilistId: request.providerId == 'anilist'
            ? request.externalId
            : request.options['anilistId']?.toString(),
        rootFolderPath: instance.defaultRootFolder,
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
      FulfillmentReleaseOverride? override;
      if (request.releaseOverride != null &&
          request.releaseOverride!['guid'] is String &&
          request.releaseOverride!['indexerId'] is int) {
        override = FulfillmentReleaseOverride(
          guid: request.releaseOverride!['guid'] as String,
          indexerId: request.releaseOverride!['indexerId'] as int,
        );
      }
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
      final job = await client.createRequest(
        FulfillmentRequestPayload(
          externalId: request.externalId,
          providerId: request.providerId,
          title: request.title,
          requestedBy: requesterUsername,
          requestedByUserId: request.requestedByUserId,
          uniseerrRequestId: request.id,
          releaseOverride: override,
          options: request.options,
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
            error: normalizedError,
            now: _clock(),
          ) ??
          database.getMediaRequestById(request.id) ??
          request;
    } finally {
      client.close();
    }
  }

  Map<String, Object?> _serializeRequest(MediaRequestRecord request) {
    final requester = request.requestedByUserId != null
        ? database.getUserById(request.requestedByUserId!)
        : null;
    final instance = request.fulfillmentInstanceId != null
        ? database.getInstanceById(request.fulfillmentInstanceId!)
        : null;
    return PortalSerializers.mediaRequest(
      request,
      requestedByUsername: requester?.username,
      targetInstanceName: instance?.name,
    );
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

  static Map<String, Object?>? _parseReleaseOverride(
    Map<String, Object?> payload,
  ) {
    final raw = payload['releaseOverride'];
    if (raw is Map) {
      return Map<String, Object?>.from(raw);
    }
    final releaseId = PortalSerializers.optionalString(payload, 'releaseId');
    if (releaseId != null) {
      final parts = releaseId.split(':');
      if (parts.length >= 3) {
        final indexerId = int.tryParse(parts[1]);
        if (indexerId != null) {
          return <String, Object?>{
            if (parts[0].trim().isNotEmpty) 'instanceId': parts[0].trim(),
            'indexerId': indexerId,
            'guid': parts.sublist(2).join(':'),
          };
        }
      }
    }
    return null;
  }
}
