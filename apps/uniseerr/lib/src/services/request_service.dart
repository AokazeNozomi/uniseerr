import 'package:http/http.dart' as http;
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/notification_client.dart';
import '../clients/radarr_client.dart';
import '../clients/scryer_client.dart';
import '../clients/sonarr_client.dart';
import '../config/uniseerr_config.dart';
import '../domain/media_identity.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'cover_store.dart';
import 'integration_service.dart';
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
    DateTime Function()? clock,
  }) : redactor = redactor ?? SecretRedactor(),
       _clock = clock ?? DateTime.now;

  final UniseerrDatabase database;
  final UniseerrConfig config;
  final IntegrationService integrationService;
  final CoverStore coverStore;
  final http.Client? httpClient;
  final http.Client? notificationHttpClient;
  final SecretRedactor redactor;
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

    if (targetInstance != null &&
        !targetInstance.mediaTypes.contains(mediaType)) {
      throw ValidationError(
        'Service instance "$requestedInstanceId" does not support media type "${mediaType.wireValue}".',
      );
    }

    await _requireOriginalsGrantIfNeeded(
      mediaType: mediaType,
      providerId: providerId,
      isAdult: isAdult,
      requesterUserId: requester.id,
      targetInstance: targetInstance,
      releaseOverride: releaseOverride,
    );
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

    if (shouldAutoApprove) {
      record = await _dispatchRequest(
        record,
        requesterUsername: requester.username,
        requestedInstanceId: requestedInstanceId,
      );
    }

    await sendNotification(
      NotificationEvent(
        eventType: shouldAutoApprove ? 'request_approved' : 'request_pending',
        title: shouldAutoApprove
            ? 'Request submitted: ${record.title}'
            : 'New request pending approval: ${record.title}',
        message: 'Requested by ${requester.username} (${mediaType.wireValue}).',
        isAdult: record.isAdult,
        mediaType: record.mediaType,
        timestamp: _clock(),
      ),
    );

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
    final resolvedTargetInstanceId =
        targetInstanceId != null && targetInstanceId.trim().isNotEmpty
        ? targetInstanceId.trim()
        : (rawOptionTarget is String && rawOptionTarget.trim().isNotEmpty
              ? rawOptionTarget.trim()
              : existing.fulfillmentInstanceId);
    final ratcheted = _enforceRequestAdultPolicy(
      existing,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: admin.allowAdult,
      overrideTargetInstanceId: targetInstanceId,
    );
    final effectiveIsAdult = ratcheted.isAdult;
    if (ratcheted.status != RequestStatus.pending) {
      throw ConflictError(
        'Only pending requests can be approved (current status: ${ratcheted.status.wireValue}).',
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
      if (!resolvedTargetInstance.mediaTypes.contains(ratcheted.mediaType)) {
        throw ValidationError(
          'Service instance "$resolvedTargetInstanceId" does not support media type "${ratcheted.mediaType.wireValue}".',
        );
      }
    }
    await _requireOriginalsGrantIfNeeded(
      mediaType: ratcheted.mediaType,
      providerId: ratcheted.providerId,
      isAdult: effectiveIsAdult,
      requesterUserId: ratcheted.requestedByUserId,
      targetInstance: resolvedTargetInstance,
      releaseOverride: ratcheted.releaseOverride,
    );
    var updated = database.approvePendingMediaRequest(requestId, now: _clock());
    final requester = ratcheted.requestedByUserId != null
        ? database.getUserById(ratcheted.requestedByUserId!)
        : null;
    updated = await _dispatchRequest(
      updated,
      requesterUsername: requester?.username ?? admin.username,
      requestedInstanceId: resolvedTargetInstanceId,
    );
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
    if (ratcheted.status != RequestStatus.pending) {
      throw ConflictError(
        'Only pending requests can be declined (current status: ${ratcheted.status.wireValue}).',
      );
    }
    final updated = database.updateMediaRequest(
      requestId,
      status: RequestStatus.denied,
      stage: 'declined',
      now: _clock(),
    );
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
        } on Object {
          // Best-effort remote cancel while honoring local cancellation.
        } finally {
          client.close();
        }
      }
    }

    final latest = database.getMediaRequestById(requestId);
    if (latest == null) {
      throw NotFoundError('Media request $requestId was not found.');
    }
    if (latest.status == RequestStatus.cancelled) {
      return _serializeRequest(latest);
    }
    if (latest.status == RequestStatus.available ||
        latest.status == RequestStatus.denied ||
        latest.status == RequestStatus.failed) {
      throw ConflictError(
        'Cannot cancel request in terminal status "${PortalSerializers.requestStatusForClient(latest.status)}".',
      );
    }

    final updated = database.updateMediaRequest(
      requestId,
      status: RequestStatus.cancelled,
      stage: 'cancelled',
      now: _clock(),
    );
    return _serializeRequest(updated);
  }

  /// Polls active Fulfillment requests (`inkarr`/`phonarr`) in batches and
  /// updates local progress and status.
  Future<int> pollActiveFulfillmentRequests() async {
    final active = database
        .listMediaRequests(allowAdult: true, limit: 500)
        .where(
          (request) =>
              request.fulfillmentInstanceId != null &&
              request.remoteRequestId != null &&
              (request.status == RequestStatus.submitted ||
                  request.status == RequestStatus.downloading ||
                  request.status == RequestStatus.processing),
        )
        .toList(growable: false);
    if (active.isEmpty) {
      return 0;
    }

    final grouped = <String, List<MediaRequestRecord>>{};
    for (final request in active) {
      grouped
          .putIfAbsent(
            request.fulfillmentInstanceId!,
            () => <MediaRequestRecord>[],
          )
          .add(request);
    }

    var updatedCount = 0;
    for (final entry in grouped.entries) {
      final instance = database.getInstanceById(entry.key);
      if (instance == null ||
          !instance.enabled ||
          (instance.kind != ServiceInstanceKind.inkarr &&
              instance.kind != ServiceInstanceKind.phonarr)) {
        continue;
      }
      final byRemoteId = <String, MediaRequestRecord>{
        for (final request in entry.value) request.remoteRequestId!: request,
      };
      final client = integrationService.createFulfillmentClient(instance);
      try {
        final statuses = await client.getRequestsStatus(
          byRemoteId.keys.toList(growable: false),
        );
        for (final status in statuses) {
          final target = byRemoteId[status.remoteRequestId];
          if (target == null) {
            continue;
          }
          final mappedStatus = parseFulfillmentStatus(status.status);
          final latest = database.getMediaRequestById(target.id);
          if (latest == null ||
              latest.fulfillmentInstanceId != instance.id ||
              latest.remoteRequestId != status.remoteRequestId ||
              !acceptsFulfillmentUpdate(
                latest,
                mappedStatus,
                status.progressPercent,
              )) {
            continue;
          }
          database.updateMediaRequest(
            target.id,
            status: mappedStatus,
            progressPercent: status.progressPercent,
            stage: status.stage,
            message: status.message,
            error: status.error,
            now: _clock(),
          );
          updatedCount += 1;
        }
      } on Object {
        // Skip unreachable instance during poll cycle.
      } finally {
        client.close();
      }
    }
    return updatedCount;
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
    } on Object {
      // Notification delivery failures never abort request state transitions.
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
          return database.updateMediaRequest(
            request.id,
            status: RequestStatus.failed,
            stage: 'failed',
            error:
                'Read-only media server "${instance.kind.wireValue}" cannot accept requests.',
            now: _clock(),
          );
      }
    } on Object catch (error) {
      return database.updateMediaRequest(
        request.id,
        status: RequestStatus.failed,
        fulfillmentInstanceId: instance.id,
        stage: 'failed',
        error: redactor.redactString(error.toString()),
        now: _clock(),
      );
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
      final rootFolder =
          instance.defaultRootFolder ??
          (await client.getRootFolders()).firstOrNull?.path;
      final profileId =
          instance.defaultQualityProfileId ??
          (await client.getQualityProfiles()).firstOrNull?.id;
      if (rootFolder == null || profileId == null) {
        throw const UpstreamError(
          'Radarr instance has no root folder or quality profile configured.',
        );
      }
      final added = await client.addMovie(
        tmdbId: tmdbId,
        title: request.title,
        rootFolderPath: rootFolder,
        qualityProfileId: profileId,
      );
      final latest = database.getMediaRequestById(request.id);
      if (latest == null ||
          !acceptsFulfillmentUpdate(latest, RequestStatus.submitted, 10)) {
        return latest ?? request;
      }
      return database.updateMediaRequest(
        request.id,
        status: RequestStatus.submitted,
        fulfillmentInstanceId: instance.id,
        remoteRequestId: '${added.id}',
        progressPercent: 10,
        stage: 'submitted',
        message: 'Queued in ${instance.name}.',
        now: _clock(),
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
      final added = await client.addSeries(
        tvdbId: tvdbId,
        title: request.title,
        rootFolderPath: rootFolder,
        qualityProfileId: profileId,
        seriesType: request.mediaType == MediaType.anime ? 'anime' : 'standard',
      );
      final latest = database.getMediaRequestById(request.id);
      if (latest == null ||
          !acceptsFulfillmentUpdate(latest, RequestStatus.submitted, 10)) {
        return latest ?? request;
      }
      return database.updateMediaRequest(
        request.id,
        status: RequestStatus.submitted,
        fulfillmentInstanceId: instance.id,
        remoteRequestId: '${added.id}',
        progressPercent: 10,
        stage: 'submitted',
        message: 'Queued in ${instance.name}.',
        now: _clock(),
      );
    } finally {
      client.close();
    }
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
      final latest = database.getMediaRequestById(request.id);
      if (latest == null ||
          !acceptsFulfillmentUpdate(latest, RequestStatus.submitted, 15)) {
        return latest ?? request;
      }
      return database.updateMediaRequest(
        request.id,
        status: RequestStatus.submitted,
        fulfillmentInstanceId: instance.id,
        remoteRequestId: result.titleId,
        progressPercent: 15,
        stage: 'queued',
        message: 'Queued in ${instance.name}.',
        now: _clock(),
      );
    } finally {
      client.close();
    }
  }

  Future<void> _requireOriginalsGrantIfNeeded({
    required MediaType mediaType,
    required String providerId,
    required bool isAdult,
    required int? requesterUserId,
    required ServiceInstanceRecord? targetInstance,
    required Map<String, Object?>? releaseOverride,
  }) async {
    final hasRelease =
        releaseOverride?['guid'] is String &&
        (releaseOverride!['guid'] as String).trim().isNotEmpty &&
        releaseOverride['indexerId'] is int;
    if (hasRelease ||
        (mediaType != MediaType.manga && mediaType != MediaType.audio)) {
      return;
    }
    final store = (await ProviderExtension.stores())[providerId];
    if (store?['downloadProtocol'] == 'originals-v1') {
      final target =
          targetInstance ??
          integrationService.selectPreferredInstance(
            mediaType == MediaType.manga
                ? ServiceInstanceKind.inkarr
                : ServiceInstanceKind.phonarr,
            isAdult: isAdult,
          );
      if (target == null) {
        throw const ServiceUnavailableError(
          'Configure a fulfillment instance first.',
        );
      }
      if (requesterUserId == null) {
        throw const ForbiddenError(
          'Allow downloads for this instance in Account.',
        );
      }
      final client = integrationService.createFulfillmentClient(target);
      try {
        final status = await client.providerSession(
          requesterUserId,
          providerId,
        );
        if (status['downloadProtocol'] != 'originals-v1' ||
            status['downloads'] != true) {
          throw const ForbiddenError(
            'Allow downloads for this instance in Account.',
          );
        }
      } finally {
        client.close();
      }
    }
    if (store?['fulfillmentUnavailable'] case final String reason) {
      throw ServiceUnavailableError(reason);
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
      database.updateMediaRequest(
        request.id,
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
      final current = database.getMediaRequestById(request.id)!;
      if (!acceptsFulfillmentUpdate(
            current,
            parseFulfillmentStatus(job.status),
            job.progressPercent,
          ) ||
          (current.remoteRequestId != null &&
              current.remoteRequestId != job.remoteRequestId)) {
        return current;
      }
      return database.updateMediaRequest(
        request.id,
        status: parseFulfillmentStatus(job.status),
        fulfillmentInstanceId: instance.id,
        remoteRequestId: job.remoteRequestId,
        progressPercent: job.progressPercent,
        stage: job.stage,
        message: job.message,
        error: job.error,
        now: _clock(),
      );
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

  static void _validateCoverUrl(String? coverUrl) {
    if (coverUrl == null) {
      return;
    }
    const coverPrefix = '/api/v1/covers/';
    if (!coverUrl.startsWith(coverPrefix) ||
        coverUrl.length == coverPrefix.length ||
        coverUrl.contains('..') ||
        coverUrl.contains(r'\') ||
        coverUrl.contains('?') ||
        coverUrl.contains('#') ||
        _invalidCoverUrlPattern.hasMatch(coverUrl)) {
      throw const ValidationError(
        'Field "coverUrl" must be a relative /api/v1/covers/ path.',
      );
    }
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
