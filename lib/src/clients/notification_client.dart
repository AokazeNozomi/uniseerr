import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import '../domain/media_identity.dart';

/// Outbound notification payload routed strictly by adult classification.
@immutable
final class NotificationEvent {
  const NotificationEvent({
    required this.eventType,
    required this.title,
    required this.message,
    required this.isAdult,
    this.mediaType,
    this.url,
    this.timestamp,
  });

  final String eventType;
  final String title;
  final String message;
  final bool isAdult;
  final MediaType? mediaType;
  final String? url;
  final DateTime? timestamp;
}

/// Outcome of attempting to deliver a notification.
@immutable
final class NotificationSendResult {
  const NotificationSendResult({
    required this.delivered,
    required this.channel,
  });

  final bool delivered;
  final String channel;
}

/// Sends Discord or generic JSON notifications over [PublicHttpClient] while
/// strictly separating SFW and adult webhook destinations.
///
/// Adult notifications never fall back to the SFW webhook URL.
class NotificationClient {
  NotificationClient({
    this.sfwWebhookUrl,
    this.adultWebhookUrl,
    this.webhookSecret,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 15),
    DateTime Function()? clock,
  }) : _httpClient = httpClient ?? PublicHttpClient(timeout: timeout),
       _ownsClient = httpClient == null,
       _redactor = redactor ?? SecretRedactor(),
       _clock = clock ?? DateTime.now {
    _redactor
      ..register(sfwWebhookUrl)
      ..register(adultWebhookUrl)
      ..register(webhookSecret);
  }

  static const String signatureHeaderName = 'x-uniseerr-signature';
  static const String timestampHeaderName = 'x-uniseerr-timestamp';

  final String? sfwWebhookUrl;
  final String? adultWebhookUrl;
  final String? webhookSecret;
  final http.Client _httpClient;
  final bool _ownsClient;
  final SecretRedactor _redactor;
  final DateTime Function() _clock;

  /// Sends [event] to the channel matching [event.isAdult].
  ///
  /// Returns `delivered: false` if the matching channel has no configured
  /// webhook URL. When [webhookSecret] is non-empty, signs the exact UTF-8
  /// request body using [HmacWebhookSigner] and attaches timestamp/signature
  /// headers.
  Future<NotificationSendResult> send(NotificationEvent event) async {
    final channel = event.isAdult ? 'adult' : 'sfw';
    final rawTarget = event.isAdult ? adultWebhookUrl : sfwWebhookUrl;
    if (rawTarget == null || rawTarget.trim().isEmpty) {
      return NotificationSendResult(delivered: false, channel: channel);
    }
    final targetUri = validateStrictPublicHttpUrl(rawTarget.trim());
    if (targetUri == null) {
      throw ForbiddenError(
        'Configured $channel notification webhook URL is blocked by outbound policy.',
      );
    }
    final payload = _isDiscordWebhook(targetUri)
        ? _buildDiscordPayload(event)
        : _buildGenericPayload(event);
    final bodyBytes = utf8.encode(jsonEncode(payload));

    final request = http.Request('POST', targetUri)
      ..headers['content-type'] = 'application/json; charset=utf-8'
      ..headers['accept'] = 'application/json'
      ..bodyBytes = bodyBytes;
    final secret = webhookSecret?.trim();
    if (secret != null && secret.isNotEmpty) {
      final timestamp = '${_clock().toUtc().millisecondsSinceEpoch ~/ 1000}';
      request.headers[timestampHeaderName] = timestamp;
      request.headers[signatureHeaderName] = HmacWebhookSigner.sign(
        secret: secret,
        timestamp: timestamp,
        body: bodyBytes,
      );
    }
    final http.Response response;
    try {
      final streamed = await _httpClient.send(request);
      response = await http.Response.fromStream(streamed);
    } on DomainError {
      rethrow;
    } catch (error) {
      throw UpstreamError(
        'Notification delivery failed: ${_redactor.redactString(error.toString())}',
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final safeBody = _redactor.redactString(response.body).trim();
      throw UpstreamError(
        safeBody.isEmpty
            ? 'HTTP ${response.statusCode} from $channel notification webhook.'
            : 'HTTP ${response.statusCode} from $channel notification webhook: $safeBody',
      );
    }
    return NotificationSendResult(delivered: true, channel: channel);
  }

  void close() {
    if (_ownsClient) {
      _httpClient.close();
    }
  }

  static bool _isDiscordWebhook(Uri uri) {
    final host = uri.host.toLowerCase();
    final isDiscordHost = host == 'discord.com' || host == 'discordapp.com';
    return isDiscordHost && uri.path.startsWith('/api/webhooks/');
  }

  static Map<String, Object?> _buildDiscordPayload(NotificationEvent event) {
    return <String, Object?>{
      'content': event.title,
      'embeds': <Map<String, Object?>>[
        <String, Object?>{
          'title': event.title,
          'description': event.message,
          if (event.url != null && event.url!.isNotEmpty) 'url': event.url,
          'color': event.isAdult ? 0xD946EF : 0x3B82F6,
          'timestamp': (event.timestamp ?? DateTime.now())
              .toUtc()
              .toIso8601String(),
          'fields': <Map<String, Object?>>[
            <String, Object?>{
              'name': 'Event',
              'value': event.eventType,
              'inline': true,
            },
            if (event.mediaType != null)
              <String, Object?>{
                'name': 'Media',
                'value': event.mediaType!.wireValue,
                'inline': true,
              },
          ],
        },
      ],
    };
  }

  static Map<String, Object?> _buildGenericPayload(NotificationEvent event) {
    return <String, Object?>{
      'event': event.eventType,
      'title': event.title,
      'message': event.message,
      'isAdult': event.isAdult,
      if (event.mediaType != null) 'mediaType': event.mediaType!.wireValue,
      if (event.url != null && event.url!.isNotEmpty) 'url': event.url,
      'timestamp': (event.timestamp ?? DateTime.now())
          .toUtc()
          .toIso8601String(),
    };
  }
}
