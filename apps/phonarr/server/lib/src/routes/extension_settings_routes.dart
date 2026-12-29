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
      final explicitName = rawName is String ? rawName.trim() : '';
      final repo = extensionService.addRepository(
        name: explicitName.isEmpty ? null : explicitName,
        indexUrl: indexUrl,
        id: body['id'] is String ? body['id'] as String : null,
      );
      try {
        final extensions = await extensionService.syncRepository(
          repo.id,
          overwriteNameFromIndex: explicitName.isEmpty,
        );
        final updatedRepo =
            extensionService.database.extensions.getRepository(repo.id) ?? repo;
        return <String, Object?>{
          ...updatedRepo.toJson(),
          'synced': extensions.length,
        };
      } on Object catch (error) {
        return <String, Object?>{
          ...repo.toJson(),
          'synced': 0,
          'syncError': extensionService.formatSafeSyncError(error),
        };
      }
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
