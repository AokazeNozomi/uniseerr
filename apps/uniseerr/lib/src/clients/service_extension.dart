import 'package:http/http.dart' as http;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import 'internal_http_client.dart';

/// Runs a built-in service adapter with a single instance-bound transport.
/// The host adds authentication after the extension has planned the request.
extension ServiceExtension on InternalHttpClient {
  Future<Object?> invoke(
    String provider,
    String operation,
    Map<String, String> headers, [
    Map<String, Object?> input = const {},
  ]) async {
    final extension = await ProviderExtension.load(provider);
    final result = await extension.invoke(
      operation,
      input,
      request: (plan) async {
        final path = plan['path']! as String;
        if (!path.startsWith('/') || path.startsWith('//')) {
          throw const ForbiddenError('Invalid service path.');
        }
        if (plan['health'] == true) {
          final response = await send(
            http.Request('GET', buildUri(path))..headers.addAll(headers),
          );
          if (response.statusCode < 200 || response.statusCode >= 300) {
            throw mapHttpError(response.statusCode, response.body);
          }
          return {'ok': true};
        }
        final value = await sendJson(
          plan['body'] == null ? 'GET' : 'POST',
          path,
          headers: headers,
          queryParameters: plan['query'] as Map<String, Object?>?,
          body: plan['body'],
        );
        return {'data': value};
      },
    );
    if (result['error'] case final String message) {
      throw UpstreamError(redactor.redactString(message));
    }
    return result['value'];
  }
}
