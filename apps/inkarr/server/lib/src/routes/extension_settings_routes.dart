import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/inkarr_models.dart';
import '../services/extension_service.dart';

/// Registers multi-ecosystem extension repository, SHA-256 TrustGate, and
/// non-secret app settings routes via [registerExtensionSettingsRoutes].
void registerExtensionAndSettingsRoutes({
  required RouteRegistry registry,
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
      final rawEcosystem = body['ecosystem'];
      if (rawName != null && rawName is! String) {
        throw const ValidationError(
          'Field "name" must be a string when provided.',
        );
      }
      if (indexUrl is! String || rawEcosystem is! String) {
        throw const ValidationError(
          'Fields "ecosystem" and "indexUrl" are required.',
        );
      }
      final ExtensionEcosystem ecosystem;
      try {
        ecosystem = ExtensionEcosystem.fromWireValue(rawEcosystem);
      } on FormatException catch (error) {
        throw ValidationError(error.message);
      }
      final repo = extensionService.addRepository(
        name: rawName is String ? rawName : null,
        ecosystem: ecosystem,
        indexUrl: indexUrl,
        id: body['id'] is String ? body['id'] as String : null,
      );
      try {
        final entries = await extensionService.syncRepository(repo.id);
        final syncedRepo =
            extensionService.database.extensions.getRepository(repo.id) ?? repo;
        return <String, Object?>{
          ...syncedRepo.toJson(),
          'synced': entries.length,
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
    syncRepository: (repoId) async =>
        (await extensionService.syncRepository(repoId))
            .map((extension) => extension.toJson())
            .toList(growable: false),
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
    updateExtensionSettings: (extensionId, updates) =>
        extensionService.updateSettings(extensionId, updates).toJson(),
    getSettings: extensionService.getAppSettings,
    saveSettings: extensionService.saveAppSettings,
  );
}
