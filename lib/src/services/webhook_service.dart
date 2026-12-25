import 'dart:convert';

import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import '../clients/notification_client.dart';
import '../domain/media_identity.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'request_service.dart';

/// Instance-bound Fulfillment Protocol v1 webhook processor.
///
/// Verifies the signature and timestamp selected by the route (300-second
/// replay window) against the exact target `instanceId`'s `webhook_secret`, and
/// rejects cross-instance updates with `403 ForbiddenError`.
class WebhookService {
  WebhookService({
    required this.database,
    required this.requestService,
    this.maxReplaySkew = const Duration(seconds: 300),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  static const String signatureHeaderName = 'x-uniseerr-signature';
  static const String timestampHeaderName = 'x-uniseerr-timestamp';

  final UniseerrDatabase database;
  final RequestService requestService;
  final Duration maxReplaySkew;
  final DateTime Function() _clock;

  /// Verifies and processes an inbound webhook for [instanceId].
  Future<Map<String, Object?>> handleFulfillmentWebhook({
    required String instanceId,
    required String? signatureHeader,
    required String? timestampHeader,
    required List<int> rawBody,
  }) async {
    final instance = database.getInstanceById(instanceId);
    final secret = instance?.webhookSecret;
    if (instance == null ||
        !instance.enabled ||
        secret == null ||
        secret.isEmpty) {
      throw const UnauthorizedError(
        'Webhook instance is not enabled or configured with a signing secret.',
        code: 'webhook_unauthorized',
      );
    }

    final verified = HmacWebhookSigner.verify(
      secret: secret,
      signatureHeader: signatureHeader?.trim(),
      timestampHeader: timestampHeader?.trim(),
      body: rawBody,
      maxSkew: maxReplaySkew,
      clock: _clock,
    );
    if (!verified) {
      throw const UnauthorizedError(
        'Invalid or expired webhook signature.',
        code: 'webhook_signature_invalid',
      );
    }

    final Map<String, Object?> decoded;
    try {
      final raw = jsonDecode(utf8.decode(rawBody));
      if (raw is! Map) {
        throw const FormatException('Webhook payload must be a JSON object.');
      }
      decoded = Map<String, Object?>.from(raw);
    } on FormatException {
      throw const ValidationError('Invalid JSON payload in webhook request.');
    }

    final FulfillmentWebhookEvent event;
    try {
      event = FulfillmentWebhookEvent.fromJson(decoded);
    } on FormatException catch (error) {
      throw ValidationError('Malformed fulfillment webhook event: $error');
    }

    if (event.instanceId != instanceId) {
      throw const ForbiddenError(
        'Webhook payload instanceId does not match target endpoint instance.',
        code: 'webhook_instance_mismatch',
      );
    }

    final target = event.uniseerrRequestId != null
        ? database.getMediaRequestById(event.uniseerrRequestId!)
        : database.getMediaRequestByRemote(
            fulfillmentInstanceId: instanceId,
            remoteRequestId: event.remoteRequestId,
          );
    if (target == null) {
      throw const NotFoundError('Referenced media request was not found.');
    }

    // Strict instance ownership anti-spoofing check.
    if (target.fulfillmentInstanceId != instanceId) {
      throw const ForbiddenError(
        'Webhook instance does not own the referenced media request.',
        code: 'webhook_cross_instance_forbidden',
      );
    }

    if (target.remoteRequestId != null &&
        target.remoteRequestId != event.remoteRequestId) {
      throw const ForbiddenError(
        'Webhook refers to a different fulfillment job.',
      );
    }
    final rawCoverUrl = target.options['coverUrl'];
    final coverIsAdult =
        rawCoverUrl is String &&
        requestService.coverStore.isCoverUrlAdult(rawCoverUrl);
    final libraryMediaId =
        event.libraryExternalId != null && event.libraryExternalId!.isNotEmpty
        ? CanonicalMediaId(
            mediaType: target.mediaType,
            providerId: target.providerId,
            externalId: event.libraryExternalId!,
          )
        : null;
    final effectiveIsAdult =
        target.isAdult ||
        event.isAdult ||
        instance.isAdult ||
        requestService.coverStore.isCanonicalMediaAdult(target.mediaId) ||
        coverIsAdult ||
        (libraryMediaId != null &&
            libraryMediaId != target.mediaId &&
            requestService.coverStore.isCanonicalMediaAdult(libraryMediaId));
    if (effectiveIsAdult) {
      if (!target.isAdult) {
        database.ratchetRequestAdult(target.id, now: _clock());
      }
      database.ratchetLibraryItemAdult(target.mediaId, now: _clock());
      requestService.coverStore.ratchetCanonicalMediaAdult(target.mediaId);
      if (libraryMediaId != null && libraryMediaId != target.mediaId) {
        database.ratchetLibraryItemAdult(libraryMediaId, now: _clock());
        requestService.coverStore.ratchetCanonicalMediaAdult(libraryMediaId);
      }
    }

    final nextStatus = RequestService.parseFulfillmentStatus(event.status);
    if (!RequestService.acceptsFulfillmentUpdate(
          target,
          nextStatus,
          event.progressPercent,
        ) ||
        (target.remoteRequestId == event.remoteRequestId &&
            target.status == nextStatus &&
            target.progressPercent == event.progressPercent &&
            target.stage == event.stage)) {
      return <String, Object?>{
        'ok': true,
        'ignored': true,
        'requestId': '${target.id}',
        'status': target.status.wireValue,
        'progressPercent': target.progressPercent,
        'stage': target.stage,
      };
    }

    final updated = database.updateMediaRequest(
      target.id,
      status: nextStatus,
      remoteRequestId: event.remoteRequestId,
      progressPercent: event.progressPercent,
      stage: event.stage,
      clearMessage: true,
      error: event.error,
      clearError: event.error == null,
      now: _clock(),
    );

    if (nextStatus == RequestStatus.available &&
        event.libraryExternalId != null &&
        event.libraryExternalId!.isNotEmpty) {
      database.upsertLibraryItem(
        id: CanonicalMediaId(
          mediaType: target.mediaType,
          providerId: target.providerId,
          externalId: event.libraryExternalId!,
        ),
        canonicalIds: <String, String>{target.providerId: target.externalId},
        title: target.title,
        isAdult: effectiveIsAdult,
        instanceId: instanceId,
        updatedAt: _clock(),
      );
    }

    if (nextStatus == RequestStatus.available ||
        nextStatus == RequestStatus.failed) {
      await requestService.sendNotification(
        NotificationEvent(
          eventType: nextStatus == RequestStatus.available
              ? 'request_available'
              : 'request_failed',
          title: nextStatus == RequestStatus.available
              ? 'Now available: ${updated.title}'
              : 'Request failed: ${updated.title}',
          message: nextStatus == RequestStatus.available
              ? 'Completed by ${instance.name}.'
              : (event.error ?? 'Fulfillment failed in ${instance.name}.'),
          isAdult: effectiveIsAdult,
          mediaType: updated.mediaType,
          timestamp: _clock(),
        ),
      );
    }

    return <String, Object?>{
      'ok': true,
      'requestId': '${updated.id}',
      'status': updated.status.wireValue,
      'progressPercent': updated.progressPercent,
      'stage': updated.stage,
    };
  }
}
