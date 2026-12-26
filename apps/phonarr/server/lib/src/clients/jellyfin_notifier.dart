import 'dart:async';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import 'internal_http_client.dart';

/// Debounced Jellyfin library refresh notifier using `X-Emby-Token`.
final class JellyfinNotifier {
  JellyfinNotifier({
    required String? baseUrl,
    required String? apiKey,
    this.libraryId,
    this.debounceDuration = const Duration(seconds: 5),
    http.Client? httpClient,
    SecretRedactor? redactor,
    Logger? logger,
    Duration timeout = const Duration(seconds: 15),
  }) : _apiKey = apiKey,
       _logger = logger ?? Logger('phonarr.jellyfin'),
       _serviceClient = baseUrl == null || baseUrl.trim().isEmpty
           ? null
           : InternalHttpClient(
               baseUrl: baseUrl,
               serviceName: 'Jellyfin',
               httpClient: httpClient,
               redactor: redactor,
               timeout: timeout,
             ) {
    _serviceClient?.redactor.register(apiKey);
  }

  final String? _apiKey;
  final String? libraryId;
  final Duration debounceDuration;
  final Logger _logger;
  final InternalHttpClient? _serviceClient;

  Timer? _debounceTimer;
  bool _pendingRefresh = false;
  bool _disposed = false;

  /// Returns `true` when Jellyfin URL and API key are configured.
  bool get isConfigured =>
      _serviceClient != null && _apiKey != null && _apiKey.isNotEmpty;

  /// Schedules a debounced refresh so bulk imports trigger a single scan.
  void scheduleRefresh() {
    if (!isConfigured || _disposed) {
      return;
    }
    _pendingRefresh = true;
    _debounceTimer?.cancel();
    _debounceTimer = Timer(debounceDuration, () {
      unawaited(flushNow());
    });
  }

  /// Sends a refresh request immediately and clears any pending debounce timer.
  Future<void> flushNow() async {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    if (!isConfigured || _disposed) {
      _pendingRefresh = false;
      return;
    }
    _pendingRefresh = false;
    final client = _serviceClient!;
    final targetLibraryId = libraryId;
    final uri = targetLibraryId != null && targetLibraryId.isNotEmpty
        ? client.buildUriWithSegments(
            <String>['Items', targetLibraryId, 'Refresh'],
            queryParameters: const <String, Object?>{
              'Recursive': 'true',
              'ImageRefreshMode': 'Default',
              'MetadataRefreshMode': 'Default',
            },
          )
        : client.buildUri('/Library/Refresh');
    try {
      final response = await client.send(
        http.Request('POST', uri)..headers['x-emby-token'] = _apiKey!,
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        _logger.warning(
          client.formatHttpErrorMessage(response.statusCode, response.body),
        );
      }
    } on DomainError catch (error) {
      _logger.warning('Jellyfin refresh failed: ${error.message}');
    }
  }

  /// Triggers an immediate refresh for a single Jellyfin [itemId].
  Future<void> refreshItem(String itemId) async {
    if (!isConfigured || _disposed) {
      return;
    }
    final client = _serviceClient!;
    final uri = client.buildUriWithSegments(
      <String>['Items', itemId, 'Refresh'],
      queryParameters: const <String, Object?>{'Recursive': 'true'},
    );
    final response = await client.send(
      http.Request('POST', uri)..headers['x-emby-token'] = _apiKey!,
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw UpstreamError(
        client.formatHttpErrorMessage(response.statusCode, response.body),
      );
    }
  }

  bool get hasPendingRefresh => _pendingRefresh;

  void dispose() {
    _disposed = true;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _serviceClient?.close();
  }
}
