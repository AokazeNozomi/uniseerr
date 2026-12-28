import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';

import '../../errors/domain_errors.dart';
import '../../fulfillment/fulfillment_models.dart';
import '../../security/constant_time.dart';
import '../../security/secret_redactor.dart';
import '../../security/service_http_client.dart';

/// Sends timestamped HMAC-SHA256 signed Fulfillment Protocol v1 webhooks.
final class WebhookDispatcher {
  WebhookDispatcher({
    required String? webhookUrl,
    required this.webhookSecret,
    required this.instanceId,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Logger? logger,
    DateTime Function()? clock,
    Duration timeout = const Duration(seconds: 15),
  }) : _logger = logger ?? Logger('arr.webhook'),
       _clock = clock ?? DateTime.now,
       _serviceClient =
           (webhookUrl == null ||
               webhookUrl.trim().isEmpty ||
               webhookSecret == null ||
               webhookSecret.isEmpty)
           ? null
           : ServiceHttpClient(
               baseUrl: webhookUrl,
               serviceName: 'webhook target',
               httpClient: httpClient,
               redactor: redactor,
               timeout: timeout,
             ) {
    if (webhookSecret != null && webhookSecret!.isNotEmpty) {
      redactor?.register(webhookSecret);
    }
    _serviceClient?.redactor.register(webhookSecret);
  }

  final String? webhookSecret;
  final String instanceId;
  final Logger _logger;
  final DateTime Function() _clock;
  final ServiceHttpClient? _serviceClient;

  /// Returns `true` when both `WEBHOOK_URL` and `WEBHOOK_SECRET` are set.
  bool get isConfigured =>
      _serviceClient != null &&
      webhookSecret != null &&
      webhookSecret!.isNotEmpty;

  /// Dispatches a signed [FulfillmentWebhookEvent] best-effort.
  Future<bool> dispatch(FulfillmentWebhookEvent event) async {
    if (!isConfigured) {
      return false;
    }
    final client = _serviceClient!;
    final bodyBytes = utf8.encode(jsonEncode(event.toJson()));
    final timestamp = (_clock().toUtc().millisecondsSinceEpoch ~/ 1000)
        .toString();
    final signature = HmacWebhookSigner.sign(
      secret: webhookSecret!,
      timestamp: timestamp,
      body: bodyBytes,
    );

    final request = http.Request('POST', client.baseUri)
      ..headers['content-type'] = 'application/json; charset=utf-8'
      ..headers['x-webhook-timestamp'] = timestamp
      ..headers['x-webhook-signature'] = signature
      ..bodyBytes = bodyBytes;

    try {
      final response = await client.send(request);
      if (response.statusCode >= 200 && response.statusCode < 300) {
        return true;
      }
      _logger.warning(
        client.formatHttpErrorMessage(response.statusCode, response.body),
      );
      return false;
    } on DomainError catch (error) {
      _logger.warning('Webhook delivery failed: ${error.message}');
      return false;
    }
  }

  void close() => _serviceClient?.close();
}
