import 'dart:async';

import 'package:shelf/shelf.dart' as shelf;

import '../../errors/domain_errors.dart';
import '../../security/setting_redaction.dart';
import '../http/http_json.dart';
import '../http/route_registry.dart';

/// Registers extension repository, TrustGate lifecycle, per-extension
/// settings, and non-secret application settings routes without coupling route
/// handlers directly to SQLite.
void registerExtensionSettingsRoutes({
  required RouteRegistry registry,
  required FutureOr<List<Map<String, Object?>>> Function() listRepositories,
  required FutureOr<Map<String, Object?>> Function(Map<String, Object?> body)
  createRepository,
  required FutureOr<void> Function(String repoId) deleteRepository,
  required FutureOr<List<Map<String, Object?>>> Function(String repoId)
  syncRepository,
  required FutureOr<List<Map<String, Object?>>> Function() listExtensions,
  required FutureOr<Map<String, Object?>> Function(String extensionId)
  installExtension,
  required FutureOr<Map<String, Object?>> Function(
    String extensionId, {
    required String expectedSha256,
  })
  approveExtension,
  required FutureOr<Map<String, Object?>> Function(String extensionId)
  disableExtension,
  required FutureOr<Map<String, Object?>> Function(
    String extensionId,
    Map<String, Object?> updates,
  )
  updateExtensionSettings,
  required FutureOr<Map<String, Object?>> Function() getSettings,
  required FutureOr<void> Function(Map<String, String> updates) saveSettings,
}) {
  registry.addProtected('GET', '/api/v1/extensions/repos', (
    shelf.Request request,
  ) async {
    return jsonResponse(200, <String, Object?>{
      'items': await listRepositories(),
    });
  });

  registry.addProtected('POST', '/api/v1/extensions/repos', (
    shelf.Request request,
  ) async {
    final body = await readJsonObject(request);
    return jsonResponse(201, await createRepository(body));
  });

  registry.addProtected1('DELETE', '/api/v1/extensions/repos/<repoId>', (
    shelf.Request request,
    String repoId,
  ) async {
    await deleteRepository(decodeRouteParam(repoId, 'repoId'));
    return jsonResponse(200, const <String, Object?>{'ok': true});
  });

  registry.addProtected1('POST', '/api/v1/extensions/repos/<repoId>/sync', (
    shelf.Request request,
    String repoId,
  ) async {
    final items = await syncRepository(decodeRouteParam(repoId, 'repoId'));
    return jsonResponse(200, <String, Object?>{'items': items});
  });

  registry.addProtected('GET', '/api/v1/extensions', (
    shelf.Request request,
  ) async {
    return jsonResponse(200, <String, Object?>{
      'items': await listExtensions(),
    });
  });

  registry.addProtected1('POST', '/api/v1/extensions/<extensionId>/install', (
    shelf.Request request,
    String extensionId,
  ) async {
    final extension = await installExtension(
      decodeRouteParam(extensionId, 'extensionId'),
    );
    return jsonResponse(200, extension);
  });

  registry.addProtected1('POST', '/api/v1/extensions/<extensionId>/approve', (
    shelf.Request request,
    String extensionId,
  ) async {
    final body = await readJsonObject(request);
    final expectedSha256 = body['expectedSha256'];
    if (expectedSha256 is! String || expectedSha256.trim().isEmpty) {
      throw const ValidationError('Field "expectedSha256" is required.');
    }
    final extension = await approveExtension(
      decodeRouteParam(extensionId, 'extensionId'),
      expectedSha256: expectedSha256,
    );
    return jsonResponse(200, extension);
  });

  registry.addProtected1('POST', '/api/v1/extensions/<extensionId>/disable', (
    shelf.Request request,
    String extensionId,
  ) async {
    final extension = await disableExtension(
      decodeRouteParam(extensionId, 'extensionId'),
    );
    return jsonResponse(200, extension);
  });

  registry.addProtected1('PUT', '/api/v1/extensions/<extensionId>/settings', (
    shelf.Request request,
    String extensionId,
  ) async {
    final body = await readJsonObject(request);
    final extension = await updateExtensionSettings(
      decodeRouteParam(extensionId, 'extensionId'),
      body,
    );
    return jsonResponse(200, extension);
  });

  registry.addProtected('GET', '/api/v1/settings', (
    shelf.Request request,
  ) async {
    return jsonResponse(200, <String, Object?>{
      'settings': await getSettings(),
    });
  });

  registry.addProtected('PUT', '/api/v1/settings', (
    shelf.Request request,
  ) async {
    final body = await readJsonObject(request);
    final rawSettings = body['settings'] is Map
        ? body['settings'] as Map
        : body;
    final updates = <String, String>{};
    for (final entry in rawSettings.entries) {
      if (entry.key is! String) {
        continue;
      }
      final key = (entry.key as String).trim();
      if (key.isEmpty || key.length > 100) {
        throw ValidationError('Invalid setting key "$key".');
      }
      if (isSecretLikeSettingKey(key)) {
        throw ValidationError(
          'Credential setting "$key" must be configured via environment variables.',
        );
      }
      updates[key] = '${entry.value ?? ''}';
    }
    await saveSettings(updates);
    return jsonResponse(200, <String, Object?>{
      'settings': await getSettings(),
    });
  });
}
