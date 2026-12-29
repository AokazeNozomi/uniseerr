import '../../errors/domain_errors.dart';
import '../../fulfillment/fulfillment_models.dart';
import '../../storage/sqlite_helpers.dart';
import '../extensions/cover_cache_service.dart';
import '../storage/arr_records.dart';
import '../storage/fulfillment_request_repository.dart';
import '../storage/job_queue_repository.dart';
import 'arr_request_matching.dart';
import 'webhook_dispatcher.dart';

/// Coordinates Fulfillment Protocol v1 request persistence, atomic queueing,
/// idempotent cancellation, status/queue queries, and catalog cover rewriting
/// across Inkarr and Phonarr.
final class ArrFulfillmentCoordinator {
  const ArrFulfillmentCoordinator({
    required this.manager,
    required this.requests,
    required this.jobs,
    required this.coverCacheService,
    required this.webhookDispatcher,
    this.clock,
  });

  final SqliteDatabaseManager manager;
  final FulfillmentRequestRepository requests;
  final JobQueueRepository jobs;
  final CoverCacheService coverCacheService;
  final WebhookDispatcher webhookDispatcher;
  final DateTime Function()? clock;

  DateTime _now() => (clock ?? DateTime.now)();

  /// Persists [payload] and enqueues a `fulfill_request` job atomically,
  /// dispatches the initial webhook, and returns the queued status snapshot.
  Future<FulfillmentJobStatus> createRequest(
    FulfillmentRequestPayload payload,
  ) async {
    if (payload.externalId.trim().isEmpty || payload.title.trim().isEmpty) {
      throw const ValidationError(
        'Request requires non-empty externalId and title.',
      );
    }
    final providerId = (payload.providerId?.trim().isNotEmpty ?? false)
        ? payload.providerId!.trim()
        : 'local';
    final nowUtc = _now();
    final now = formatSqliteUtcTimestamp(nowUtc);
    final remoteRequestId = generateFulfillmentRequestId();
    final isAdult = payload.isAdult || payload.options['isAdult'] == true;

    final record = FulfillmentRequestRecord(
      remoteRequestId: remoteRequestId,
      uniseerrRequestId: payload.uniseerrRequestId,
      providerId: providerId,
      externalId: payload.externalId.trim(),
      title: payload.title.trim(),
      requestedBy: payload.requestedBy.trim(),
      requestedByUserId: payload.requestedByUserId,
      status: 'queued',
      progressPercent: 0,
      stage: 'queued',
      message: 'Request queued for fulfillment.',
      isAdult: isAdult,
      createdAt: now,
      updatedAt: now,
    );
    manager.runInImmediateTransaction((txDatabase) {
      requests.insert(record);
      jobs.enqueueInTransaction(
        txDatabase,
        jobType: 'fulfill_request',
        payload: <String, Object?>{
          'remoteRequestId': remoteRequestId,
          'request': payload.toJson(),
        },
        maxAttempts: 3,
        nextRunAt: nowUtc,
        now: nowUtc,
      );
    });

    final status = record.toJobStatus();
    await webhookDispatcher.dispatch(
      FulfillmentWebhookEvent(
        instanceId: webhookDispatcher.instanceId,
        remoteRequestId: remoteRequestId,
        uniseerrRequestId: record.uniseerrRequestId,
        status: status.status,
        progressPercent: status.progressPercent,
        stage: status.stage,
        isAdult: record.isAdult,
      ),
    );
    return status;
  }

  /// Returns fulfillment statuses for [ids] (or recent requests when empty).
  List<FulfillmentJobStatus> getRequestsStatus(List<String> ids) {
    final records = ids.isEmpty
        ? requests.listRecent()
        : requests.listByIds(ids);
    return records
        .map((record) => record.toJobStatus())
        .toList(growable: false);
  }

  /// Cancels an active fulfillment request idempotently inside a single
  /// immediate transaction. Throws [NotFoundError] when missing and
  /// [ConflictError] when already `completed` or `failed`.
  Future<FulfillmentJobStatus> cancelRequest(String remoteRequestId) async {
    final result = manager.runInImmediateTransaction((txDatabase) {
      final existing = requests.findById(remoteRequestId);
      if (existing == null) {
        throw NotFoundError('Request "$remoteRequestId" was not found.');
      }
      if (existing.status == 'cancelled') {
        return (record: existing, transitioned: false);
      }
      if (existing.status == 'completed' || existing.status == 'failed') {
        throw ConflictError(
          'Cannot cancel request "${existing.remoteRequestId}" '
          'because it is already ${existing.status}.',
        );
      }
      jobs.cancelForRequestInTransaction(txDatabase, remoteRequestId);
      final updated = requests.updateProgress(
        remoteRequestId: remoteRequestId,
        status: 'cancelled',
        progressPercent: existing.progressPercent,
        stage: 'cancelled',
        message: 'Request cancelled by caller.',
      )!;
      return (record: updated, transitioned: true);
    });
    if (result.transitioned) {
      await webhookDispatcher.dispatch(
        FulfillmentWebhookEvent(
          instanceId: webhookDispatcher.instanceId,
          remoteRequestId: result.record.remoteRequestId,
          uniseerrRequestId: result.record.uniseerrRequestId,
          status: result.record.status,
          progressPercent: result.record.progressPercent,
          stage: result.record.stage,
          isAdult: result.record.isAdult,
        ),
      );
    }
    return result.record.toJobStatus();
  }

  /// Lists recent background queue jobs bounded to `[1, 500]`.
  List<JobRecord> listQueue({int limit = 100}) =>
      jobs.listRecent(limit: limit.clamp(1, 500));

  /// Rewrites a catalog item's canonical URL and registers its cover image as
  /// an opaque token via [registerImage].
  static FulfillmentCatalogItem rewriteCatalogItemCover({
    required String providerId,
    required FulfillmentCatalogItem item,
    required String? Function(String? rawUrl) registerImage,
  }) {
    return FulfillmentCatalogItem(
      providerId: providerId,
      externalId: item.externalId,
      canonicalUrl: sanitizePublicCanonicalUrl(item.canonicalUrl),
      title: item.title,
      subtitle: item.subtitle,
      creators: item.creators,
      tags: item.tags,
      language: item.language,
      contentRating: item.contentRating,
      coverRef: registerImage(item.coverRef),
      metrics: item.metrics,
    );
  }

  /// Rewrites a catalog detail's canonical URL, cover, previews, and optional
  /// audio preview URL using caller-supplied sanitizers.
  static FulfillmentCatalogDetail rewriteCatalogDetailCover({
    required String providerId,
    required FulfillmentCatalogDetail detail,
    required String? Function(String? rawUrl) registerImage,
    String? Function(String? rawUrl)? sanitizeAudioPreviewUrl,
  }) {
    final safePreviewRefs = <String>[];
    for (final rawPreview in detail.previewRefs) {
      final token = registerImage(rawPreview);
      if (token != null) {
        safePreviewRefs.add(token);
      }
    }
    return FulfillmentCatalogDetail(
      providerId: providerId,
      externalId: detail.externalId,
      canonicalUrl: sanitizePublicCanonicalUrl(detail.canonicalUrl),
      title: detail.title,
      subtitle: detail.subtitle,
      creators: detail.creators,
      tags: detail.tags,
      language: detail.language,
      contentRating: detail.contentRating,
      coverRef: registerImage(detail.coverRef),
      metrics: detail.metrics,
      description: detail.description,
      previewRefs: safePreviewRefs,
      audioPreviewRef: sanitizeAudioPreviewUrl == null
          ? detail.audioPreviewRef
          : sanitizeAudioPreviewUrl(detail.audioPreviewRef),
      unitCount: detail.unitCount,
      releaseDate: detail.releaseDate,
    );
  }
}
