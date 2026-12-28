import 'dart:io';

import 'package:meta/meta.dart';

import '../../errors/domain_errors.dart';
import '../../indexers/prowlarr_client.dart';
import '../../indexers/qbittorrent_client.dart';
import '../../indexers/remote_path_mapper.dart';
import '../../indexers/sabnzbd_client.dart';
import '../../security/secret_redactor.dart';
import '../storage/arr_records.dart';

/// Result returned by [ArrDownloadPoller.poll].
@immutable
sealed class DownloadPollOutcome {
  const DownloadPollOutcome();
}

/// Download completed and resolved to a verified local path.
final class DownloadCompleted extends DownloadPollOutcome {
  const DownloadCompleted({required this.client, required this.localPath});

  final String client;
  final String localPath;
}

/// Download is actively progressing.
final class DownloadProgress extends DownloadPollOutcome {
  const DownloadProgress({
    required this.client,
    required this.progressPercent,
    required this.message,
  });

  final String client;
  final double progressPercent;
  final String message;
}

/// Download entered a terminal failure state on the download client.
final class DownloadFailed extends DownloadPollOutcome {
  const DownloadFailed({required this.client, required this.errorMessage});

  final String client;
  final String errorMessage;
}

/// Download has not yet appeared in a terminal or reporting state.
final class DownloadPending extends DownloadPollOutcome {
  const DownloadPending();
}

/// Shared Prowlarr grab, SABnzbd/qBittorrent polling, release matching,
/// progress-dedup, and remote-path mapping helper for Inkarr and Phonarr.
final class ArrDownloadPoller {
  ArrDownloadPoller({
    required this.dataDirectory,
    required this.category,
    this.prowlarrClient,
    this.sabnzbdClient,
    this.qbittorrentClient,
    this.remotePathMapper,
    SecretRedactor? redactor,
  }) : _redactor = redactor ?? SecretRedactor();

  static const Set<String> _qbittorrentFailureStates = <String>{
    'error',
    'missingfiles',
  };

  final Directory dataDirectory;
  final String category;
  final ProwlarrClient? prowlarrClient;
  final SabnzbdClient? sabnzbdClient;
  final QbittorrentClient? qbittorrentClient;
  final RemotePathMapper? remotePathMapper;
  final SecretRedactor _redactor;

  /// Grabs a release via the configured [prowlarrClient].
  Future<void> grabRelease({required String guid, required int indexerId}) {
    final client = prowlarrClient;
    if (client == null) {
      throw const ServiceUnavailableError('Prowlarr client is not configured.');
    }
    return client.grabRelease(guid: guid, indexerId: indexerId);
  }

  /// Resolves a download client path through [remotePathMapper] or strictly
  /// within [dataDirectory], rejecting symlink segments beforehand.
  String mapRemoteStoragePath(String host, String remotePath) {
    final mapper = remotePathMapper;
    if (mapper == null) {
      return RemotePathMapper.resolveLocalPath(
        root: dataDirectory,
        candidatePath: remotePath,
      );
    }
    return mapper.mapPath(host: host, remotePath: remotePath);
  }

  /// Polls SABnzbd history and qBittorrent torrents for the matching download
  /// in [category].
  Future<DownloadPollOutcome> poll({
    required String externalId,
    String? downloadId,
    String? releaseTitle,
    int sabHistoryLimit = 50,
  }) async {
    final candidateCodes = collectCandidateWorkCodes(
      downloadId: downloadId,
      externalId: externalId,
      releaseTitle: releaseTitle,
    );

    final sabnzbd = sabnzbdClient;
    if (sabnzbd != null) {
      final history = await sabnzbd.getHistory(
        category: category,
        limit: sabHistoryLimit,
      );
      for (final item in history) {
        final matches = matchesDownload(
          itemId: item.nzoId,
          itemName: item.name,
          downloadId: downloadId,
          externalId: externalId,
          releaseTitle: releaseTitle,
          candidateCodes: candidateCodes,
        );
        if (!matches) {
          continue;
        }
        final lowerStatus = item.status.toLowerCase();
        if (lowerStatus == 'failed') {
          return DownloadFailed(
            client: 'sabnzbd',
            errorMessage:
                'SABnzbd download failed: '
                '${_redactor.redactString(item.failMessage ?? "unknown error")}',
          );
        }
        if (lowerStatus == 'completed' &&
            item.storagePath != null &&
            item.storagePath!.isNotEmpty) {
          return DownloadCompleted(
            client: 'sabnzbd',
            localPath: mapRemoteStoragePath('sabnzbd', item.storagePath!),
          );
        }
      }
    }

    final qbittorrent = qbittorrentClient;
    if (qbittorrent != null) {
      final torrents = await qbittorrent.listTorrents(category: category);
      for (final item in torrents) {
        final matches = matchesDownload(
          itemId: item.hash,
          itemName: item.name,
          downloadId: downloadId,
          externalId: externalId,
          releaseTitle: releaseTitle,
          candidateCodes: candidateCodes,
        );
        if (!matches) {
          continue;
        }
        final lowerState = item.state.toLowerCase();
        if (_qbittorrentFailureStates.contains(lowerState)) {
          return DownloadFailed(
            client: 'qbittorrent',
            errorMessage:
                'qBittorrent download failed (${item.state}): '
                '${_redactor.redactString(item.name)}',
          );
        }
        if (item.progressPercent >= 100 && item.contentPath.isNotEmpty) {
          return DownloadCompleted(
            client: 'qbittorrent',
            localPath: mapRemoteStoragePath('qbittorrent', item.contentPath),
          );
        }
        return DownloadProgress(
          client: 'qbittorrent',
          progressPercent: 10 + (item.progressPercent * 0.6),
          message: 'Downloading via qBittorrent.',
        );
      }
    }

    return const DownloadPending();
  }

  /// Collects uppercase `RJ`/`BJ`/`VJ` work codes when no exact [downloadId]
  /// is available.
  static Set<String> collectCandidateWorkCodes({
    String? downloadId,
    required String externalId,
    String? releaseTitle,
  }) {
    if (downloadId != null && downloadId.trim().isNotEmpty) {
      return const <String>{};
    }
    final codes = <String>{};
    for (final source in <String?>[externalId, releaseTitle]) {
      if (source == null || source.isEmpty) {
        continue;
      }
      final workCode = extractWorkCode(source);
      if (workCode != null) {
        codes.add(workCode);
      }
    }
    return codes;
  }

  /// Matches a download client item against an exact [downloadId], exact
  /// [releaseTitle], extracted work codes, or [externalId] boundary match.
  static bool matchesDownload({
    required Set<String> candidateCodes,
    required String itemId,
    required String itemName,
    required String? downloadId,
    required String externalId,
    String? releaseTitle,
  }) {
    if (downloadId != null && downloadId.trim().isNotEmpty) {
      return itemId.toLowerCase() == downloadId.trim().toLowerCase();
    }
    final normalizedItemName = itemName.trim().toLowerCase();
    final normalizedReleaseTitle = releaseTitle?.trim().toLowerCase();
    if (normalizedReleaseTitle != null &&
        normalizedReleaseTitle.isNotEmpty &&
        normalizedItemName == normalizedReleaseTitle) {
      return true;
    }
    for (final code in candidateCodes) {
      final codePattern = RegExp(
        '(?<![A-Za-z0-9])${RegExp.escape(code)}(?![A-Za-z0-9])',
        caseSensitive: false,
      );
      if (codePattern.hasMatch(itemName)) {
        return true;
      }
    }
    final trimmedExternalId = externalId.trim();
    if (trimmedExternalId.length < 6) {
      return false;
    }
    final boundaryPattern = RegExp(
      '(?<![A-Za-z0-9])${RegExp.escape(trimmedExternalId)}(?![A-Za-z0-9])',
      caseSensitive: false,
    );
    return boundaryPattern.hasMatch(itemName);
  }

  /// Returns `true` when [nextProgressPercent] represents a meaningful change
  /// from [previousProgressPercent] (deduplicating noisy poll updates).
  static bool shouldEmitProgressUpdate({
    required double? previousProgressPercent,
    required double nextProgressPercent,
    double minDelta = 1.0,
  }) {
    if (previousProgressPercent == null) {
      return true;
    }
    if (nextProgressPercent >= 100 && previousProgressPercent < 100) {
      return true;
    }
    return (nextProgressPercent - previousProgressPercent).abs() >= minDelta;
  }
}
