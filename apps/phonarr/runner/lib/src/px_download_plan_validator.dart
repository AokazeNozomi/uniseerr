import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'px_manifest.dart';

/// Validates every URL, path, header, entry count, duplicate relative path, and
/// cumulative byte limit emitted by an extension's `getDownloadPlan` call.
void validatePxDownloadPlan(
  DownloadPlan plan,
  PxManifest manifest, {
  required int maxPlanEntries,
  required int maxPlanTotalBytes,
}) {
  var cumulativeBytes = 0;
  switch (plan) {
    case ArchiveDownloadPlan(:final volumes):
      if (volumes.isEmpty) {
        throw const UpstreamError(
          'Extension archive download plan must contain at least one volume.',
        );
      }
      if (volumes.length > maxPlanEntries) {
        throw UpstreamError(
          'Extension archive download plan exceeds maximum of $maxPlanEntries volumes.',
        );
      }
      for (final volume in volumes) {
        validateAllowedPublicHttpUrl(
          volume.url,
          allowedHosts: manifest.allowedHosts,
        );
        validateStrictFilename(volume.filename);
        sanitizeHttpHeaders(volume.headers);
        cumulativeBytes = _addEntryBytes(
          cumulativeBytes,
          volume.sizeBytes,
          maxPlanTotalBytes: maxPlanTotalBytes,
          entryLabel: 'volume',
        );
      }
    case FileTreeDownloadPlan(:final files):
      if (files.isEmpty) {
        throw const UpstreamError(
          'Extension file_tree download plan must contain at least one file.',
        );
      }
      if (files.length > maxPlanEntries) {
        throw UpstreamError(
          'Extension file_tree download plan exceeds maximum of $maxPlanEntries files.',
        );
      }
      final seenRelativePaths = <String>{};
      for (final file in files) {
        validateAllowedPublicHttpUrl(
          file.url,
          allowedHosts: manifest.allowedHosts,
        );
        final validatedPath = validateStrictRelativePath(file.relativePath);
        if (!seenRelativePaths.add(validatedPath.toLowerCase())) {
          throw UpstreamError(
            'Extension file_tree download plan contains duplicate relativePath "$validatedPath".',
          );
        }
        sanitizeHttpHeaders(file.headers);
        cumulativeBytes = _addEntryBytes(
          cumulativeBytes,
          file.sizeBytes,
          maxPlanTotalBytes: maxPlanTotalBytes,
          entryLabel: 'file',
        );
      }
  }
}

int _addEntryBytes(
  int cumulativeBytes,
  int? sizeBytes, {
  required int maxPlanTotalBytes,
  required String entryLabel,
}) {
  if (sizeBytes == null) {
    return cumulativeBytes;
  }
  if (sizeBytes < 0) {
    throw UpstreamError(
      'Extension download $entryLabel sizeBytes must not be negative.',
    );
  }
  if (sizeBytes > maxPlanTotalBytes - cumulativeBytes) {
    throw UpstreamError(
      'Extension download plan exceeds maximum total size of $maxPlanTotalBytes bytes.',
    );
  }
  return cumulativeBytes + sizeBytes;
}
