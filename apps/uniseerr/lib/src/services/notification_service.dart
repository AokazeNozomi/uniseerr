import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/notification_client.dart';
import '../storage/uniseerr_database.dart';

/// Delivers outbound notifications while strictly isolating SFW and adult
/// webhook destinations (breaking `IssueService -> RequestService` coupling).
class NotificationService {
  NotificationService({
    required this.database,
    this.httpClient,
    SecretRedactor? redactor,
    Logger? logger,
    DateTime Function()? clock,
  }) : redactor = redactor ?? SecretRedactor(),
       _logger = logger ?? Logger('uniseerr.notifications'),
       _clock = clock ?? DateTime.now;

  final UniseerrDatabase database;
  final http.Client? httpClient;
  final SecretRedactor redactor;
  final Logger _logger;
  final DateTime Function() _clock;

  /// Sends [event] to the matching SFW or adult webhook URL when configured.
  Future<void> send(NotificationEvent event) async {
    final sfwUrl = database.settings.get('sfwWebhookUrl');
    final adultUrl = database.settings.get('adultWebhookUrl');
    if ((event.isAdult && (adultUrl == null || adultUrl.isEmpty)) ||
        (!event.isAdult && (sfwUrl == null || sfwUrl.isEmpty))) {
      return;
    }
    final client = NotificationClient(
      sfwWebhookUrl: sfwUrl,
      adultWebhookUrl: adultUrl,
      webhookSecret: database.settings.get('webhookSecret'),
      httpClient: httpClient,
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
}
