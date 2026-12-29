import 'package:logging/logging.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/notification_client.dart';
import '../domain/adult_policy.dart';
import '../domain/media_identity.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'cover_store.dart';
import 'integration_service.dart';
import 'notification_service.dart';

/// Monotonic fulfillment state machine, inbound status updater, background
/// request poller, library ownership reconciler, and adult-policy ratcheter.
final class RequestReconciler {
  const RequestReconciler({
    required this.database,
    required this.integrationService,
    required this.coverStore,
    required this.notificationService,
    required this.redactor,
    required this.logger,
    required this.clock,
  });

  final UniseerrDatabase database;
  final IntegrationService integrationService;
  final CoverStore coverStore;
  final NotificationService notificationService;
  final SecretRedactor redactor;
  final Logger logger;
  final DateTime Function() clock;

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

  /// Ensures a slow response or repeated callback cannot regress a newer state.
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

  /// Resolves adult classification for [existing] using optional pre-loaded
  /// batch maps to avoid N+1 lookups on list endpoints.
  bool resolveRequestAdult(
    MediaRequestRecord existing, {
    String? overrideTargetInstanceId,
    Map<String, ServiceInstanceRecord>? instancesById,
    Map<CanonicalMediaId, LibraryItemRecord>? libraryById,
    Set<CanonicalMediaId>? adultRequestIds,
  }) {
    if (existing.isAdult) {
      return true;
    }
    if (libraryById != null && adultRequestIds != null) {
      if ((libraryById[existing.mediaId]?.isAdult ?? false) ||
          adultRequestIds.contains(existing.mediaId) ||
          coverStore.isMediaAdult(
            existing.mediaId,
            instancesById: instancesById,
          )) {
        return true;
      }
    } else if (coverStore.isCanonicalMediaAdult(existing.mediaId)) {
      return true;
    }
    final rawCoverUrl = existing.options['coverUrl'];
    if (rawCoverUrl is String) {
      final token = CoverStore.extractTokenFromUrl(rawCoverUrl);
      if (token != null && instancesById != null) {
        if (coverStore.isTokenAdult(
          token,
          instancesById: instancesById,
          skipCanonicalDbCheck: true,
        )) {
          return true;
        }
      } else if (coverStore.isCoverUrlAdult(rawCoverUrl)) {
        return true;
      }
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
      if (candidateId != null && candidateId.isNotEmpty) {
        final instance = instancesById != null
            ? instancesById[candidateId]
            : database.instances.getInstanceById(candidateId);
        if (instance?.isAdult == true) {
          return true;
        }
      }
    }
    return false;
  }

  /// Ratchets [existing] if newly classified adult and enforces [AdultPolicy].
  MediaRequestRecord enforceRequestAdultPolicy(
    MediaRequestRecord existing, {
    required bool serverAllowAdult,
    required bool userAllowAdult,
    String? overrideTargetInstanceId,
  }) {
    final effectiveIsAdult = resolveRequestAdult(
      existing,
      overrideTargetInstanceId: overrideTargetInstanceId,
    );
    var current = existing;
    if (effectiveIsAdult && !existing.isAdult) {
      database.requests.ratchetRequestAdult(existing.id, now: clock());
      coverStore.ratchetCanonicalMediaAdult(existing.mediaId);
      current = database.requests.getMediaRequestById(existing.id) ?? existing;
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

  /// Applies a monotonic fulfillment status update (shared by inbound
  /// webhooks and background polling).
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
        ? database.library.getLibraryItem(libraryMediaId)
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
        database.requests.ratchetRequestAdult(target.id, now: clock());
      }
      database.library.ratchetLibraryItemAdult(target.mediaId, now: clock());
      coverStore.ratchetCanonicalMediaAdult(target.mediaId);
      if (libraryMediaId != null && libraryMediaId != target.mediaId) {
        database.library.ratchetLibraryItemAdult(libraryMediaId, now: clock());
        coverStore.ratchetCanonicalMediaAdult(libraryMediaId);
      }
    }

    final nextStatus = parseFulfillmentStatus(rawStatus);
    final updated = database.requests.transitionIfAccepted(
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
      now: clock(),
    );
    if (updated == null) {
      final latest = database.requests.getMediaRequestById(target.id);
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
      database.library.upsertLibraryItem(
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
        updatedAt: clock(),
      );
    }

    if ((nextStatus == RequestStatus.available ||
            nextStatus == RequestStatus.failed) &&
        !allowLibraryPromotion &&
        !effectiveIsAdult) {
      logger.warning(
        'Skipping unverified library promotion / SFW notification for '
        'request=${updated.id} status=${nextStatus.wireValue} '
        'instance=${instance.id} because job.isAdult was omitted.',
      );
    } else if (nextStatus == RequestStatus.available ||
        nextStatus == RequestStatus.failed) {
      await notificationService.send(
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
          timestamp: clock(),
        ),
      );
    }
    return (record: updated, applied: true);
  }

  /// Polls active Fulfillment requests in batches and reconciles remaining
  /// active `*arr`/Scryer requests against confirmed on-disk `library_items`.
  Future<Map<String, Object?>> pollActiveRequests() async {
    final activeRequests = database.requests.listActiveMediaRequests();
    var updatedCount = 0;
    var errorCount = 0;

    final instancesById = database.instances.getInstancesByIds(
      activeRequests
          .map((request) => request.fulfillmentInstanceId)
          .whereType<String>()
          .where((id) => id.isNotEmpty),
    );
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
      final instance = instancesById[instanceId];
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
      final instance = instancesById[entry.key];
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
              final normalizedMessage = normalizeOptionalText(job.message);
              final outcome = await applyFulfillmentStatusUpdate(
                target: target,
                instance: instance,
                rawStatus: job.status,
                progressPercent: job.progressPercent,
                remoteRequestId: job.remoteRequestId,
                stage: job.stage,
                message: normalizedMessage,
                clearMessage: normalizedMessage == null,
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
        logger.warning(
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
      final current = database.requests.getMediaRequestById(original.id);
      if (current == null ||
          const <RequestStatus>{
                RequestStatus.submitted,
                RequestStatus.downloading,
                RequestStatus.processing,
              }.contains(current.status) ==
              false) {
        continue;
      }
      final matched = database.library.findMatchingLibraryItemForRequest(
        current,
      );
      if (matched == null || matched.instanceId == null) {
        continue;
      }
      final effectiveIsAdult =
          resolveRequestAdult(
            current,
            overrideTargetInstanceId: matched.instanceId,
          ) ||
          matched.isAdult ||
          coverStore.isCanonicalMediaAdult(matched.id);
      if (effectiveIsAdult) {
        if (!current.isAdult) {
          database.requests.ratchetRequestAdult(current.id, now: clock());
        }
        database.library.ratchetLibraryItemAdult(matched.id, now: clock());
        coverStore.ratchetCanonicalMediaAdult(current.mediaId);
        coverStore.ratchetCanonicalMediaAdult(matched.id);
      }
      final updated = database.requests.transitionIfAccepted(
        current.id,
        predicate: (latest) =>
            acceptsFulfillmentUpdate(latest, RequestStatus.available, 100),
        status: RequestStatus.available,
        progressPercent: 100,
        stage: 'available',
        clearMessage: true,
        clearError: true,
        now: clock(),
      );
      if (updated != null) {
        updatedCount += 1;
        final sourceInstance = database.instances.getInstanceById(
          matched.instanceId!,
        );
        await notificationService.send(
          NotificationEvent(
            eventType: 'request_available',
            title: 'Now available: ${updated.title}',
            message: sourceInstance != null
                ? 'Detected in ${sourceInstance.name}.'
                : 'Detected in synced library.',
            isAdult: effectiveIsAdult,
            mediaType: updated.mediaType,
            timestamp: clock(),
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
}
