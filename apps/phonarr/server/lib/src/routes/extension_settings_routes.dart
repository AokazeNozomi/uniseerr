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
    createRepository: (body) async {
      final rawName = body['name'];
      final indexUrl = body['indexUrl'];
      if (rawName != null && rawName is! String) {
        throw const ValidationError(
          'Field "name" must be a string when provided.',
        );
      }
      if (indexUrl is! String) {
        throw const ValidationError('Field "indexUrl" is required.');
      }
      return extensionService.addAndSyncRepository(
        name: rawName is String ? rawName : null,
        indexUrl: indexUrl,
        id: body['id'] is String ? body['id'] as String : null,
      );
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
