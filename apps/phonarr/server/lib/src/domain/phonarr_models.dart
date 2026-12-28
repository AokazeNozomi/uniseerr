import 'package:meta/meta.dart';
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Supported KeigoSub LRC rendering modes.
const Set<String> validLrcModes = <String>{'en-only', 'bilingual'};

/// Default LRC rendering mode when unset on a fresh installation.
const String defaultLrcMode = 'bilingual';

/// Normalizes [rawMode] (trim, lowercase, `'en'` -> `'en-only'`), returning
/// `null` when [rawMode] is not a string, is blank, or is unrecognized.
String? tryNormalizeLrcMode(Object? rawMode) {
  if (rawMode is! String) {
    return null;
  }
  final normalized = rawMode.trim().toLowerCase();
  if (normalized.isEmpty) {
    return null;
  }
  final canonical = normalized == 'en' ? 'en-only' : normalized;
  return validLrcModes.contains(canonical) ? canonical : null;
}

/// Resolves an LRC mode against [fallback] and [defaultLrcMode], throwing
/// [ValidationError] when an explicit non-null [rawMode] is invalid.
String resolveLrcMode(Object? rawMode, {String? fallback}) {
  if (rawMode == null) {
    return tryNormalizeLrcMode(fallback) ?? defaultLrcMode;
  }
  final normalized = tryNormalizeLrcMode(rawMode);
  if (normalized == null) {
    throw ValidationError(
      'Parameter "lrcMode" must be one of: ${validLrcModes.join(', ')}.',
    );
  }
  return normalized;
}

/// Configured external `.px` extension repository.
@immutable
final class ExtensionRepository {
  const ExtensionRepository({
    required this.id,
    required this.name,
    required this.indexUrl,
    required this.enabled,
    this.lastSyncedAt,
    required this.createdAt,
  });

  final String id;
  final String name;
  final String indexUrl;
  final bool enabled;
  final String? lastSyncedAt;
  final String createdAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'name': name,
    'indexUrl': indexUrl,
    'enabled': enabled,
    if (lastSyncedAt != null) 'lastSyncedAt': lastSyncedAt,
    'createdAt': createdAt,
  };
}

/// Installed or discovered `.px` extension governed by the SHA-256 TrustGate.
@immutable
final class InstalledExtension {
  const InstalledExtension({
    required this.id,
    required this.repoId,
    required this.name,
    required this.version,
    required this.downloadUrl,
    required this.sha256,
    this.approvedSha256,
    required this.status,
    required this.allowedHosts,
    required this.jpProxyPolicy,
    required this.contentRating,
    required this.capabilities,
    required this.settings,
    this.artifactPath,
    required this.updatedAt,
  });

  final String id;
  final String repoId;
  final String name;
  final String version;
  final String downloadUrl;
  final String sha256;
  final String? approvedSha256;
  final ExtensionStatus status;
  final List<String> allowedHosts;
  final JpProxyPolicy jpProxyPolicy;
  final String contentRating;
  final List<String> capabilities;
  final Map<String, Object?> settings;
  final String? artifactPath;
  final String updatedAt;

  bool get isApprovedAndMatched =>
      status == ExtensionStatus.approved &&
      approvedSha256 != null &&
      approvedSha256!.isNotEmpty &&
      approvedSha256 == sha256;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'repoId': repoId,
    'name': name,
    'version': version,
    'downloadUrl': downloadUrl,
    'sha256': sha256,
    if (approvedSha256 != null) 'approvedSha256': approvedSha256,
    'status': status.wireValue,
    'allowedHosts': allowedHosts,
    'jpProxyPolicy': jpProxyPolicy.wireValue,
    'contentRating': contentRating,
    'capabilities': capabilities,
    'settings': redactSecretSettings(settings),
    'installed': artifactPath != null && artifactPath!.isNotEmpty,
    'updatedAt': updatedAt,
  };
}

/// Promoted ASMR/voicework library record.
@immutable
final class AsmrWorkRecord {
  const AsmrWorkRecord({
    required this.externalId,
    required this.providerId,
    this.workCode,
    required this.title,
    this.circle,
    required this.voiceActors,
    required this.tags,
    required this.isAdult,
    required this.relativePath,
    required this.trackCount,
    required this.hasScripts,
    required this.hasExtras,
    required this.extrasCount,
    this.lrcMode,
    this.subtitlesStatus,
    this.subtitlesError,
    this.audioFormat,
    this.jellyfinItemId,
    required this.updatedAt,
  });

  final String externalId;
  final String providerId;
  final String? workCode;
  final String title;
  final String? circle;
  final List<String> voiceActors;
  final List<String> tags;
  final bool isAdult;
  final String relativePath;
  final int trackCount;
  final bool hasScripts;
  final bool hasExtras;
  final int extrasCount;
  final String? lrcMode;
  final String? subtitlesStatus;
  final String? subtitlesError;
  final String? audioFormat;
  final String? jellyfinItemId;
  final String updatedAt;

  /// Converts this record to the Fulfillment Protocol v1 library DTO.
  FulfillmentLibraryItem toFulfillmentLibraryItem({
    Map<String, Object?> extraCapabilitiesState = const <String, Object?>{},
  }) {
    final canonicalIds = <String, String>{
      providerId: externalId,
      if (workCode != null && workCode!.isNotEmpty) 'workCode': workCode!,
    };
    final coverUrl =
        '/api/v1/library/${Uri.encodeComponent(externalId)}/cover'
        '?providerId=${Uri.encodeComponent(providerId)}';
    return FulfillmentLibraryItem(
      externalId: externalId,
      providerId: providerId,
      canonicalIds: canonicalIds,
      title: title,
      subtitle: circle,
      isAdult: isAdult,
      mediaServerHint: jellyfinItemId != null
          ? 'jellyfin:$jellyfinItemId'
          : 'jellyfin',
      coverUrl: coverUrl,
      capabilitiesState: <String, Object?>{
        'trackCount': trackCount,
        'hasScripts': hasScripts,
        'hasExtras': hasExtras,
        'extrasCount': extrasCount,
        'voiceActors': voiceActors,
        'tags': tags,
        'relativePath': relativePath,
        if (audioFormat != null) 'format': audioFormat,
        if (lrcMode != null) 'lrcMode': lrcMode,
        if (subtitlesStatus != null) 'subtitlesStatus': subtitlesStatus,
        if (subtitlesError != null) 'subtitlesError': subtitlesError,
        if (jellyfinItemId != null) 'jellyfinItemId': jellyfinItemId,
        ...extraCapabilitiesState,
      },
      updatedAt: updatedAt,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'externalId': externalId,
    'providerId': providerId,
    if (workCode != null) 'workCode': workCode,
    'title': title,
    if (circle != null) 'circle': circle,
    'voiceActors': voiceActors,
    'tags': tags,
    'isAdult': isAdult,
    'relativePath': relativePath,
    'trackCount': trackCount,
    'hasScripts': hasScripts,
    'hasExtras': hasExtras,
    'extrasCount': extrasCount,
    if (audioFormat != null) 'format': audioFormat,
    if (lrcMode != null) 'lrcMode': lrcMode,
    if (subtitlesStatus != null) 'subtitlesStatus': subtitlesStatus,
    if (subtitlesError != null) 'subtitlesError': subtitlesError,
    if (jellyfinItemId != null) 'jellyfinItemId': jellyfinItemId,
    'updatedAt': updatedAt,
  };
}
