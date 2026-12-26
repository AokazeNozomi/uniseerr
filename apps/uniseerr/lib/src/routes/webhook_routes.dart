import 'package:shelf/shelf.dart' as shelf;

import '../services/webhook_service.dart';
import 'route_registry.dart';

/// Registers instance-bound Fulfillment Protocol v1 webhook routes.
void registerWebhookRoutes(
  RouteRegistry routes, {
  required WebhookService webhookService,
}) {
  routes.post('/api/v1/webhooks/fulfillment/<instanceId>', (
    shelf.Request request,
    String instanceId,
  ) async {
    final rawBody = await readBoundedBytes(request, maxBytes: 1024 * 1024);
    // Select a complete header family. Never combine different signers' fields.
    final useWebhook =
        request.headers.containsKey('x-webhook-signature') ||
        request.headers.containsKey('x-webhook-timestamp');
    final result = await webhookService.handleFulfillmentWebhook(
      instanceId: decodePathParam(instanceId, 'instanceId'),
      signatureHeader:
          request.headers[useWebhook
              ? 'x-webhook-signature'
              : WebhookService.signatureHeaderName],
      timestampHeader:
          request.headers[useWebhook
              ? 'x-webhook-timestamp'
              : WebhookService.timestampHeaderName],
      rawBody: rawBody,
    );
    return jsonResponse(result);
  });
}
