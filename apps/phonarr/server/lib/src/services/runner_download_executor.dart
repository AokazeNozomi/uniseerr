import 'dart:io';
import 'dart:math';

import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/runner_rpc_client.dart';
import '../domain/phonarr_models.dart';
import '../pipeline/archive_classifier.dart';

final class _PlannedDownloadEntry {
  const _PlannedDownloadEntry({
    required this.url,
    required this.headers,
    required this.destinationRelativePath,
  });

  final String url;
  final Map<String, String> headers;
  final String destinationRelativePath;
}

/// Executes validated runner [DownloadPlan] payloads using one shared download
/// loop enforcing entry caps, duplicate-path rejection, cancellation checks,
/// and cumulative byte quotas.
final class RunnerDownloadExecutor {
  const RunnerDownloadExecutor({
    required this.runnerClient,
    required this.maxDownloadBytes,
    required this.maxPlanEntries,
    required this.maxTotalDownloadBytes,
  });

  final RunnerRpcClient runnerClient;
  final int maxDownloadBytes;
  final int maxPlanEntries;
  final int maxTotalDownloadBytes;

  Future<List<File>> execute({
    required String remoteRequestId,
    required InstalledExtension extension,
    required DownloadPlan plan,
    required Directory destinationDirectory,
    required bool preferLossless,
    required bool Function(String remoteRequestId) isRequestInactive,
  }) {
    final entries = _buildEntries(plan, preferLossless: preferLossless);
    return _downloadEntries(
      remoteRequestId: remoteRequestId,
      extension: extension,
      entries: entries,
      destinationDirectory: destinationDirectory,
      isRequestInactive: isRequestInactive,
    );
  }

  List<_PlannedDownloadEntry> _buildEntries(
    DownloadPlan plan, {
    required bool preferLossless,
  }) {
    switch (plan) {
      case ArchiveDownloadPlan(:final volumes):
        if (volumes.length > maxPlanEntries) {
          throw TerminalJobError(
            'Download plan exceeded maximum entry count ($maxPlanEntries).',
          );
        }
        final seenVolumeNames = <String>{};
        final entries = <_PlannedDownloadEntry>[];
        for (var index = 0; index < volumes.length; index++) {
          final volume = volumes[index];
          final baseName = sanitizeFilename(
            volume.filename,
            fallback: 'part.zip',
          );
          var candidate = baseName;
          var suffix = index + 1;
          while (!seenVolumeNames.add(candidate.toLowerCase())) {
            candidate = '${suffix.toString().padLeft(3, '0')}_$baseName';
            suffix += 1;
          }
          entries.add(
            _PlannedDownloadEntry(
              url: volume.url,
              headers: volume.headers,
              destinationRelativePath: candidate,
            ),
          );
        }
        return entries;

      case FileTreeDownloadPlan(:final files):
        if (files.length > maxPlanEntries) {
          throw TerminalJobError(
            'Download plan exceeded maximum entry count ($maxPlanEntries).',
          );
        }
        final seenRelativePaths = <String>{};
        for (final file in files) {
          final validatedRelative = ArchiveExtractor.validateEntryPath(
            file.relativePath,
          );
          if (!seenRelativePaths.add(validatedRelative.toLowerCase())) {
            throw TerminalJobError(
              'Download plan contains duplicate relativePath "$validatedRelative".',
            );
          }
        }
        final prunedPlan = preferLossless
            ? ArchiveClassifier.pruneRedundantLossyDownloadPlan(plan)
            : plan;
        return prunedPlan.files
            .map(
              (entry) => _PlannedDownloadEntry(
                url: entry.url,
                headers: entry.headers,
                destinationRelativePath: ArchiveExtractor.validateEntryPath(
                  entry.relativePath,
                ),
              ),
            )
            .toList(growable: false);
    }
  }

  Future<List<File>> _downloadEntries({
    required String remoteRequestId,
    required InstalledExtension extension,
    required List<_PlannedDownloadEntry> entries,
    required Directory destinationDirectory,
    required bool Function(String remoteRequestId) isRequestInactive,
  }) async {
    final downloaded = <File>[];
    var totalDownloadedBytes = 0;
    for (final entry in entries) {
      if (isRequestInactive(remoteRequestId)) {
        return downloaded;
      }
      final remainingBytes = maxTotalDownloadBytes - totalDownloadedBytes;
      if (remainingBytes <= 0) {
        throw TerminalJobError(
          'Download plan exceeded maximum total download size '
          '($maxTotalDownloadBytes bytes).',
        );
      }
      final perFileMaxBytes = min(maxDownloadBytes, remainingBytes);
      final target = File(
        resolvePathWithinRoot(
          destinationDirectory,
          entry.destinationRelativePath,
        ),
      );
      final StreamedMediaFileResult result;
      try {
        result = await runnerClient.streamMediaToFile(
          RunnerFetchMediaRequest(
            url: entry.url,
            headers: entry.headers,
            allowedHosts: extension.allowedHosts,
            maxBytes: perFileMaxBytes,
            jpProxyPolicy: extension.jpProxyPolicy,
          ),
          target,
          maxBytes: perFileMaxBytes,
        );
      } on UpstreamError catch (error) {
        if (error.code == 'response_size_exceeded') {
          if (remainingBytes < maxDownloadBytes) {
            throw TerminalJobError(
              'Download plan exceeded maximum total download size '
              '($maxTotalDownloadBytes bytes).',
            );
          }
          throw TerminalJobError(
            'Download entry exceeded maximum file size '
            '($maxDownloadBytes bytes).',
          );
        }
        rethrow;
      }
      if (result.sizeBytes > remainingBytes) {
        if (await target.exists()) {
          await target.delete();
        }
        throw TerminalJobError(
          'Download plan exceeded maximum total download size '
          '($maxTotalDownloadBytes bytes).',
        );
      }
      totalDownloadedBytes += result.sizeBytes;
      downloaded.add(result.file);
    }
    return downloaded;
  }
}
