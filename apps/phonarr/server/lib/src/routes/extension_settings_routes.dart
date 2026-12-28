import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../services/extension_service.dart';
import '../services/fulfillment_service.dart';

/// Registers extension repository, SHA-256 TrustGate, and non-secret app
/// settings routes via shared [registerExtensionSettingsRoutes].
void registerExtensionAndSettingsRoutes({
  required RouteRegistry registry,
  required FulfillmentService fulfillmentService,
  required ExtensionService extensionService,
}) {
  registerExtensionSettingsRoutes(
    registry: registry,
    listRepositories: () => extensionService
        .listRepositories()
        .map((repo) => repo.toJson())
        .toList(growable: false),
    createRepository: (body) {
      final name = body['name'];
      final indexUrl = body['indexUrl'];
      if (name is! String || indexUrl is! String) {
        throw const ValidationError('Both "name" and "indexUrl" are required.');
      }
      final repo = extensionService.addRepository(
        name: name,
        indexUrl: indexUrl,
        id: body['id'] is String ? body['id'] as String : null,
      );
      return repo.toJson();
    },
    deleteRepository: extensionService.deleteRepository,
    syncRepository: (repoId) async {
      final extensions = await extensionService.syncRepository(repoId);
      return extensions
          .map((extension) => extension.toJson())
          .toList(growable: false);
    },
    listExtensions: () => extensionService
        .listExtensions()
        .map((extension) => extension.toJson())
        .toList(growable: false),
    installExtension: (extensionId) async =>
        (await extensionService.installExtension(extensionId)).toJson(),
    approveExtension: (extensionId, {required expectedSha256}) async =>
        (await extensionService.approveExtension(
          extensionId,
          expectedSha256: expectedSha256,
        )).toJson(),
    disableExtension: (extensionId) async =>
        (await extensionService.disableExtension(extensionId)).toJson(),
    updateExtensionSettings: (extensionId, updates) async =>
        (await extensionService.updateSettings(extensionId, updates)).toJson(),
    getSettings: fulfillmentService.getSettings,
    saveSettings: fulfillmentService.saveSettings,
  );
}
