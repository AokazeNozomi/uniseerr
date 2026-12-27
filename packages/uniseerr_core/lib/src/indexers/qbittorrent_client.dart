import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import '../errors/domain_errors.dart';
import '../security/secret_redactor.dart';
import '../security/service_http_client.dart';

/// Torrent status entry returned by qBittorrent's Web API v2.
@immutable
final class QbittorrentItem {
  const QbittorrentItem({
    required this.hash,
    required this.name,
    required this.state,
    required this.category,
    required this.progressPercent,
    required this.contentPath,
    required this.savePath,
  });

  final String hash;
  final String name;
  final String state;
  final String category;
  final double progressPercent;
  final String contentPath;
  final String savePath;
}

/// Client for qBittorrent's Web API v2 using in-memory session cookies.
class QbittorrentClient {
  QbittorrentClient({
    required String baseUrl,
    required this._username,
    required this._password,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 30),
  }) : _serviceClient = ServiceHttpClient(
         baseUrl: baseUrl,
         serviceName: 'qBittorrent',
         httpClient: httpClient,
         redactor: redactor,
         timeout: timeout,
       ) {
    _serviceClient.redactor.register(_password);
  }

  final String _username;
  final String _password;
  final ServiceHttpClient _serviceClient;
  String? _sessionCookie;

  /// Authenticates against `/api/v2/auth/login` and stores the session cookie
  /// in memory.
  Future<void> login() async {
    final request = http.Request('POST', _buildUri('/api/v2/auth/login'))
      ..headers['content-type'] = 'application/x-www-form-urlencoded'
      ..bodyFields = <String, String>{
        'username': _username,
        'password': _password,
      };
    final response = await _sendRaw(request);
    if (response.statusCode != 200 || response.body.trim() != 'Ok.') {
      throw const UnauthorizedError('Authentication failed.');
    }
    final cookiePair = _extractSidCookie(response.headers['set-cookie']);
    if (cookiePair != null) {
      _sessionCookie = cookiePair;
      _serviceClient.redactor.registerEphemeral(cookiePair);
      final separatorIndex = cookiePair.indexOf('=');
      if (separatorIndex >= 0) {
        _serviceClient.redactor.registerEphemeral(
          cookiePair.substring(separatorIndex + 1),
        );
      }
    }
  }

  Future<bool> testConnection() async {
    await login();
    final response = await _sendAuthenticated('GET', '/api/v2/app/version');
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _serviceClient.mapHttpError(response.statusCode, response.body);
    }
    return response.body.trim().isNotEmpty;
  }

  Future<void> addTorrentUrl({
    required String url,
    required String category,
  }) async {
    final response = await _sendAuthenticated(
      'POST',
      '/api/v2/torrents/add',
      formFields: <String, String>{'urls': url, 'category': category},
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _serviceClient.mapHttpError(response.statusCode, response.body);
    }
    if (response.body.trim() == 'Fails.') {
      throw const UpstreamError('qBittorrent rejected torrent.');
    }
  }

  Future<List<QbittorrentItem>> listTorrents({String? category}) async {
    final response = await _sendAuthenticated(
      'GET',
      '/api/v2/torrents/info',
      queryParameters: category != null && category.isNotEmpty
          ? <String, String>{'category': category}
          : null,
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _serviceClient.mapHttpError(response.statusCode, response.body);
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      throw const UpstreamError('qBittorrent returned invalid JSON.');
    }
    if (decoded is! List) {
      throw const UpstreamError('Expected JSON array from qBittorrent.');
    }
    final items = <QbittorrentItem>[];
    for (final row in decoded) {
      if (row is! Map) {
        continue;
      }
      final hash = row['hash'];
      if (hash is! String) {
        continue;
      }
      final rawProgress = row['progress'];
      final progress =
          (rawProgress is num ? rawProgress.toDouble() : 0.0) * 100;
      items.add(
        QbittorrentItem(
          hash: hash,
          name: (row['name'] as String?) ?? '',
          state: (row['state'] as String?) ?? 'unknown',
          category: (row['category'] as String?) ?? '',
          progressPercent: progress.clamp(0.0, 100.0).toDouble(),
          contentPath: (row['content_path'] as String?) ?? '',
          savePath: (row['save_path'] as String?) ?? '',
        ),
      );
    }
    return items;
  }

  /// Releases underlying HTTP client resources if owned by this instance.
  void close() => _serviceClient.close();

  Future<http.Response> _sendAuthenticated(
    String method,
    String apiPath, {
    Map<String, String>? queryParameters,
    Map<String, String>? formFields,
  }) async {
    if (_sessionCookie == null) {
      await login();
    }
    final firstResponse = await _sendRaw(
      _buildRequest(
        method,
        apiPath,
        queryParameters: queryParameters,
        formFields: formFields,
      ),
    );
    if (firstResponse.statusCode != 403) {
      return firstResponse;
    }

    // Retry once after refreshing an expired session cookie.
    _sessionCookie = null;
    await login();
    return _sendRaw(
      _buildRequest(
        method,
        apiPath,
        queryParameters: queryParameters,
        formFields: formFields,
      ),
    );
  }

  http.Request _buildRequest(
    String method,
    String apiPath, {
    Map<String, String>? queryParameters,
    Map<String, String>? formFields,
  }) {
    final request = http.Request(
      method,
      _buildUri(apiPath, queryParameters: queryParameters),
    );
    if (_sessionCookie != null) {
      request.headers['cookie'] = _sessionCookie!;
    }
    if (formFields != null) {
      request.headers['content-type'] = 'application/x-www-form-urlencoded';
      request.bodyFields = formFields;
    }
    return request;
  }

  Uri _buildUri(String apiPath, {Map<String, String>? queryParameters}) =>
      _serviceClient.buildUri(apiPath, queryParameters: queryParameters);

  Future<http.Response> _sendRaw(http.BaseRequest request) =>
      _serviceClient.send(request);

  static String? _extractSidCookie(String? setCookieHeader) {
    if (setCookieHeader == null || setCookieHeader.isEmpty) {
      return null;
    }
    final match = RegExp(r'\b(SID=[^;,\s]+)').firstMatch(setCookieHeader);
    return match?.group(1);
  }
}
