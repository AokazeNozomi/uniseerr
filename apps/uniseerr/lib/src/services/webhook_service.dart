import 'dart:convert';

import 'package:uniseerr_core/uniseerr_core.dart';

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
    final instance = database.instances.getInstanceById(instanceId);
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

    final normalizedRemoteRequestId = normalizeOptionalText(
      event.remoteRequestId,
    );
    final normalizedStage = normalizeOptionalText(event.stage);
    final normalizedError = normalizeOptionalText(event.error);

    final target = event.uniseerrRequestId != null
        ? database.requests.getMediaRequestById(event.uniseerrRequestId!)
        : (normalizedRemoteRequestId != null
              ? database.requests.getMediaRequestByRemote(
                  fulfillmentInstanceId: instanceId,
                  remoteRequestId: normalizedRemoteRequestId,
                )
              : null);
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
        normalizedRemoteRequestId != null &&
        target.remoteRequestId != normalizedRemoteRequestId) {
      throw const ForbiddenError(
        'Webhook refers to a different fulfillment job.',
      );
    }
    final outcome = await requestService.applyFulfillmentStatusUpdate(
      target: target,
      instance: instance,
      rawStatus: event.status,
      progressPercent: event.progressPercent,
      remoteRequestId: normalizedRemoteRequestId,
      stage: normalizedStage,
      clearMessage: true,
      error: normalizedError,
      eventIsAdult: event.isAdult,
      libraryExternalId: event.libraryExternalId,
    );
    return <String, Object?>{
      'ok': true,
      if (!outcome.applied) 'ignored': true,
      'requestId': '${outcome.record.id}',
      'status': outcome.record.status.wireValue,
      'progressPercent': outcome.record.progressPercent,
      'stage': outcome.record.stage,
    };
  }
}
