import 'dart:convert';

import 'package:http/http.dart' as http;

import '../errors/domain_errors.dart';
import '../security/secret_redactor.dart';
import '../security/service_http_client.dart';
import 'fulfillment_models.dart';
import 'json_readers.dart';

/// Client for communicating with Inkarr and Phonarr over Fulfillment Protocol v1.
///
/// Uses `NoRedirectHttpClient` by default so API keys never leak across
/// redirects and internal homelab hostnames remain reachable.
class FulfillmentClient {
  FulfillmentClient({
    required String baseUrl,
    required this._apiKey,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 30),
  }) : _serviceClient = ServiceHttpClient(
         baseUrl: baseUrl,
         serviceName: 'fulfillment service',
         httpClient: httpClient,
         redactor: redactor,
         timeout: timeout,
       ) {
    _serviceClient.redactor.register(_apiKey);
  }

  final String _apiKey;
  final ServiceHttpClient _serviceClient;

  /// Fetches service status, capabilities, and enabled providers.
  Future<FulfillmentSystemStatus> getSystemStatus() async {
    final json = await _sendJson('GET', const <String>[
      'api',
      'v1',
      'system',
      'status',
    ]);
    return _decodeModel(
      () => FulfillmentSystemStatus.fromJson(json),
      'system status',
    );
  }

  /// Submits a new fulfillment request.
  Future<FulfillmentJobStatus> createRequest(
    FulfillmentRequestPayload payload,
  ) async {
    final json = await _sendJson('POST', const <String>[
      'api',
      'v1',
      'requests',
    ], body: payload.toJson());
    return _decodeModel(
      () => FulfillmentJobStatus.fromJson(json),
      'request status',
    );
  }

  /// Fetches statuses for the specified [remoteRequestIds].
  Future<List<FulfillmentJobStatus>> getRequestsStatus(
    List<String> remoteRequestIds,
  ) async {
    if (remoteRequestIds.isEmpty) {
      return const <FulfillmentJobStatus>[];
    }
    final decoded = await _sendRawJson(
      'GET',
      const <String>['api', 'v1', 'requests', 'status'],
      queryParameters: <String, Object?>{'ids': remoteRequestIds},
    );
    return _decodeModel(
      () =>
          _extractItemList(decoded)
              .map(FulfillmentJobStatus.fromJson)
              .toList(growable: false),
      'request status list',
    );
  }

  /// Cancels an active fulfillment request.
  Future<FulfillmentJobStatus> cancelRequest(String remoteRequestId) async {
    final json = await _sendJson('POST', <String>[
      'api',
      'v1',
      'requests',
      remoteRequestId,
      'cancel',
    ], body: const <String, Object?>{});
    return _decodeModel(
      () => FulfillmentJobStatus.fromJson(json),
      'request status',
    );
  }

  static T _decodeModel<T>(T Function() parse, String label) {
    try {
      return parse();
    } on FormatException catch (error) {
      throw UpstreamError(
        'Malformed $label from fulfillment service: ${error.message}',
      );
    }
  }

  /// Releases underlying HTTP client resources if owned by this instance.
  void close() => _serviceClient.close();

  Map<String, String> _baseHeaders() => <String, String>{
    'x-api-key': _apiKey,
    'accept': 'application/json',
  };

  Uri _buildUri(
    List<String> segments, {
    Map<String, Object?>? queryParameters,
  }) => _serviceClient.buildUriWithSegments(
    segments,
    queryParameters: queryParameters,
  );

  http.Request _buildJsonRequest(
    String method,
    List<String> segments, {
    Map<String, Object?>? queryParameters,
    Map<String, Object?>? body,
  }) {
    final request = http.Request(
      method,
      _buildUri(segments, queryParameters: queryParameters),
    );
    request.headers.addAll(_baseHeaders());
    if (body != null) {
      request.headers['content-type'] = 'application/json; charset=utf-8';
      request.body = jsonEncode(body);
    }
    return request;
  }

  Future<Map<String, Object?>> _sendJson(
    String method,
    List<String> segments, {
    Map<String, Object?>? queryParameters,
    Map<String, Object?>? body,
  }) async {
    final decoded = await _sendRawJson(
      method,
      segments,
      queryParameters: queryParameters,
      body: body,
    );
    if (decoded is Map) {
      return JsonReaders.requireObjectMap(decoded);
    }
    throw const UpstreamError('Expected JSON object from fulfillment service.');
  }

  Future<Object?> _sendRawJson(
    String method,
    List<String> segments, {
    Map<String, Object?>? queryParameters,
    Map<String, Object?>? body,
  }) async {
    final response = await _send(
      _buildJsonRequest(
        method,
        segments,
        queryParameters: queryParameters,
        body: body,
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _mapHttpError(response.statusCode, response.body);
    }
    if (response.body.isEmpty) {
      return const <String, Object?>{};
    }
    try {
      return jsonDecode(response.body);
    } on FormatException {
      throw const UpstreamError(
        'Fulfillment service returned invalid JSON response.',
      );
    }
  }

  Future<http.Response> _send(http.BaseRequest request) =>
      _serviceClient.send(request);

  DomainError _mapHttpError(int statusCode, String rawBody) =>
      _serviceClient.mapHttpError(statusCode, rawBody);

  static List<Map<String, Object?>> _extractItemList(Object? decoded) {
    final Object? rawList;
    if (decoded is List) {
      rawList = decoded;
    } else if (decoded is Map && decoded['items'] is List) {
      rawList = decoded['items'];
    } else {
      throw const UpstreamError(
        'Expected JSON array or {"items": [...]} from fulfillment service.',
      );
    }
    try {
      return JsonReaders.objectList(rawList);
    } on FormatException {
      throw const UpstreamError(
        'Expected JSON object element in fulfillment response list.',
      );
    }
  }
}
