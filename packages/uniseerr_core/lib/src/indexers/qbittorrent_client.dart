import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import '../errors/domain_errors.dart';
import '../extensions/provider.dart';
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
    final extension = await ProviderExtension.load('qbittorrent');
    String? header;
    final result = await extension.invoke(
      'login',
      {},
      request: (plan) async {
        final request = http.Request('POST', _buildUri(plan['path']! as String))
          ..headers['content-type'] = 'application/x-www-form-urlencoded'
          ..bodyFields = {'username': _username, 'password': _password};
        final response = await _sendRaw(request);
        if (response.statusCode != 200) {
          throw const UnauthorizedError('Authentication failed.');
        }
        header = response.headers['set-cookie'];
        return {'body': response.body};
      },
    );
    if (result['ok'] != true) {
      throw const UnauthorizedError('Authentication failed.');
    }
    final setCookie = header;
    final cookiePair = _extractSidCookie(setCookie);
    if (cookiePair != null) {
      _sessionCookie = cookiePair;
      _serviceClient.redactor.register(cookiePair);
      final separatorIndex = cookiePair.indexOf('=');
      if (separatorIndex >= 0) {
        _serviceClient.redactor.register(
          cookiePair.substring(separatorIndex + 1),
        );
      }
    }
  }

  Future<Map<String, Object?>> _invoke(
    String op,
    Map<String, Object?> input,
  ) async {
    final extension = await ProviderExtension.load('qbittorrent');
    return extension.invoke(
      op,
      input,
      request: (plan) async {
        final form = (plan['form'] as Map<String, Object?>?)
            ?.cast<String, String>();
        final query = (plan['query'] as Map<String, Object?>?)
            ?.cast<String, String>();
        final response = await _sendAuthenticated(
          form == null ? 'GET' : 'POST',
          plan['path']! as String,
          queryParameters: query,
          formFields: form,
        );
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw _mapError(response.statusCode, response.body);
        }
        return {'body': response.body};
      },
    );
  }

  Future<bool> testConnection() async {
    await login();
    return (await _invoke('test', {}))['ok'] == true;
  }

  Future<void> addTorrentUrl({
    required String url,
    required String category,
  }) async {
    await _invoke('add', {'url': url, 'category': category});
  }

  Future<List<QbittorrentItem>> listTorrents({String? category}) async {
    final data = await _invoke('list', {'category': category});
    return [
      for (final row
          in (data['items']! as List<Object?>).cast<Map<String, Object?>>())
        QbittorrentItem(
          hash: row['hash']! as String,
          name: row['name']! as String,
          state: row['state']! as String,
          category: row['category']! as String,
          progressPercent: (row['progress']! as num).toDouble(),
          contentPath: row['contentPath']! as String,
          savePath: row['savePath']! as String,
        ),
    ];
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

  DomainError _mapError(int statusCode, String rawBody) {
    final message = _serviceClient.formatHttpErrorMessage(statusCode, rawBody);
    return switch (statusCode) {
      401 => UnauthorizedError(message),
      403 => ForbiddenError(message),
      404 => NotFoundError(message),
      _ => UpstreamError(message),
    };
  }

  static String? _extractSidCookie(String? setCookieHeader) {
    if (setCookieHeader == null || setCookieHeader.isEmpty) {
      return null;
    }
    final match = RegExp(r'\b(SID=[^;,\s]+)').firstMatch(setCookieHeader);
    return match?.group(1);
  }
}
