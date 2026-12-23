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
    final result = await webhookService.handleFulfillmentWebhook(
      instanceId: decodePathParam(instanceId, 'instanceId'),
      signatureHeader: request.headers[WebhookService.signatureHeaderName],
      timestampHeader: request.headers[WebhookService.timestampHeaderName],
      rawBody: rawBody,
    );
    return jsonResponse(result);
  });
}
