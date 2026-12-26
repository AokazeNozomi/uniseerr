import 'package:meta/meta.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

const List<String> _reservedInternalDomains = <String>[
  'localhost',
  'local',
  'internal',
  'home.arpa',
];

final RegExp _allowedHostLabelPattern = RegExp(
  r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$',
);

bool _isReservedOrSingleLabelDomain(String domain) {
  var normalized = domain.trim().toLowerCase();
  while (normalized.endsWith('.')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  if (normalized.isEmpty) {
    return true;
  }
  for (final reserved in _reservedInternalDomains) {
    if (normalized == reserved || normalized.endsWith('.$reserved')) {
      return true;
    }
  }
  return normalized.split('.').length < 2;
}

bool _isValidPublicDomainName(String domain) {
  if (domain.length > 253 ||
      domain.startsWith('.') ||
      domain.endsWith('.') ||
      domain.contains('..')) {
    return false;
  }
  final labels = domain.split('.');
  if (labels.length < 2) {
    return false;
  }
  if (!labels.every(_allowedHostLabelPattern.hasMatch)) {
    return false;
  }
  return !_isReservedOrSingleLabelDomain(domain);
}

/// Validates that [rawUrl] is a strictly formed public HTTP(S) URL whose host
/// is either a globally routable IP literal or a multi-label non-reserved
/// domain name.
///
/// Combines [validatePublicHttpUrl] with rejection of single-label hostnames
/// (for example `prowlarr`, `localhost`) and reserved internal domains
/// (`localhost`, `local`, `internal`, `home.arpa`, and any subdomain thereof).
Uri? validateStrictPublicHttpUrl(String rawUrl, {bool httpsOnly = false}) {
  final validated = validatePublicHttpUrl(rawUrl, httpsOnly: httpsOnly);
  if (validated == null) {
    return null;
  }
  final ipAddress = parseIpAddress(validated.host);
  if (ipAddress != null) {
    return isPublicIpAddress(ipAddress) ? validated : null;
  }
  if (_isReservedOrSingleLabelDomain(validated.host)) {
    return null;
  }
  return validated;
}

/// Canonicalizes a host allowlist for consistent storage and TrustGate
/// comparison (trimmed, lowercase, trailing dot removed, deduplicated, sorted).
///
/// Rejects single-label hostnames, reserved internal domains (`localhost`,
/// `local`, `internal`, `home.arpa` and subdomains), malformed wildcards, and
/// non-public IP literals.
List<String> canonicalizeAllowedHosts(Iterable<String> rawHosts) {
  final unique = <String>{};
  for (final rawHost in rawHosts) {
    var normalized = rawHost.trim().toLowerCase();
    while (normalized.endsWith('.')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    if (normalized.isEmpty) {
      continue;
    }
    if (normalized == '*') {
      throw const ValidationError(
        'Bare wildcard "*" is forbidden in allowedHosts.',
      );
    }
    if (normalized.startsWith('*.')) {
      final baseDomain = normalized.substring(2);
      if (baseDomain.isEmpty ||
          baseDomain.contains('*') ||
          parseIpAddress(baseDomain) != null ||
          !_isValidPublicDomainName(baseDomain)) {
        throw ValidationError('Invalid wildcard host entry: "$rawHost".');
      }
      unique.add('*.$baseDomain');
      continue;
    }
    if (normalized.contains('*')) {
      throw ValidationError('Invalid wildcard host entry: "$rawHost".');
    }
    final ipAddress = parseIpAddress(normalized);
    if (ipAddress != null) {
      if (!isPublicIpAddress(ipAddress)) {
        throw ValidationError(
          'Non-public IP literal is forbidden in allowedHosts: "$rawHost".',
        );
      }
      unique.add(ipAddress.address.toLowerCase());
      continue;
    }
    if (!_isValidPublicDomainName(normalized)) {
      throw ValidationError(
        'Disallowed host entry in allowedHosts: "$rawHost".',
      );
    }
    unique.add(normalized);
  }
  final sorted = unique.toList(growable: false)..sort();
  return List<String>.unmodifiable(sorted);
}

/// Returns `true` when [host] matches an exact host or `*.example.com`
/// subdomain wildcard in [allowedHosts]. Never matches bare `*` or wildcard IP
/// literals.
bool isHostAllowedByPatterns(String host, List<String> allowedHosts) {
  if (allowedHosts.isEmpty) {
    return false;
  }
  var normalizedHost = host.trim().toLowerCase();
  if (normalizedHost.isEmpty) {
    return false;
  }
  if (normalizedHost.startsWith('[') && normalizedHost.endsWith(']')) {
    normalizedHost = normalizedHost.substring(1, normalizedHost.length - 1);
  }
  while (normalizedHost.endsWith('.')) {
    normalizedHost = normalizedHost.substring(0, normalizedHost.length - 1);
  }
  if (normalizedHost.isEmpty) {
    return false;
  }
  final hostIp = parseIpAddress(normalizedHost);
  if (hostIp != null) {
    final canonicalIp = hostIp.address.toLowerCase();
    return allowedHosts.any((rawEntry) {
      final entry = rawEntry.trim().toLowerCase();
      if (entry.isEmpty || entry == '*' || entry.startsWith('*.')) {
        return false;
      }
      final entryIp = parseIpAddress(entry);
      return entryIp != null && entryIp.address.toLowerCase() == canonicalIp;
    });
  }
  for (final rawEntry in allowedHosts) {
    var entry = rawEntry.trim().toLowerCase();
    while (entry.endsWith('.')) {
      entry = entry.substring(0, entry.length - 1);
    }
    if (entry.isEmpty || entry == '*') {
      continue;
    }
    if (entry.startsWith('*.')) {
      final suffix = entry.substring(2);
      if (suffix.isEmpty ||
          suffix.contains('*') ||
          parseIpAddress(suffix) != null) {
        continue;
      }
      if (normalizedHost.endsWith('.$suffix') &&
          normalizedHost.length > suffix.length + 1) {
        return true;
      }
      continue;
    }
    if (entry.contains('*')) {
      continue;
    }
    if (normalizedHost == entry) {
      return true;
    }
  }
  return false;
}

/// TrustGate lifecycle state for an installed `.px` extension bundle.
enum ExtensionStatus {
  pendingApproval('pending_approval'),
  approved('approved'),
  digestChanged('digest_changed'),
  disabled('disabled');

  const ExtensionStatus(this.wireValue);

  final String wireValue;

  static ExtensionStatus fromWireValue(String raw) {
    for (final status in ExtensionStatus.values) {
      if (status.wireValue == raw) {
        return status;
      }
    }
    throw FormatException('Unknown ExtensionStatus: "$raw".');
  }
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

/// Sentinel substituted in serialized API responses for non-empty secret-like
/// per-extension setting values.
const String redactedSettingSentinel = '[REDACTED]';

/// Returns `true` when [key] matches a credential, token, or cookie naming
/// pattern (`secret`, `password`, `apikey`, `api_key`, `token`, `cookie`).
bool isSecretLikeSettingKey(String key) {
  final lower = key.toLowerCase();
  return lower.contains('secret') ||
      lower.contains('password') ||
      lower.contains('apikey') ||
      lower.contains('api_key') ||
      lower.contains('token') ||
      lower.contains('cookie');
}

Map<String, Object?> _redactSecretSettings(Map<String, Object?> settings) {
  if (settings.isEmpty) {
    return settings;
  }
  return <String, Object?>{
    for (final entry in settings.entries)
      entry.key:
          isSecretLikeSettingKey(entry.key) &&
              entry.value != null &&
              (entry.value is! String || (entry.value as String).isNotEmpty)
          ? redactedSettingSentinel
          : entry.value,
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
    'settings': _redactSecretSettings(settings),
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
      capabilitiesState: <String, Object?>{
        'trackCount': trackCount,
        'hasScripts': hasScripts,
        'hasExtras': hasExtras,
        'extrasCount': extrasCount,
        'voiceActors': voiceActors,
        'tags': tags,
        'relativePath': relativePath,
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
    if (jellyfinItemId != null) 'jellyfinItemId': jellyfinItemId,
    'updatedAt': updatedAt,
  };
}

/// Persisted Fulfillment Protocol v1 request record.
@immutable
final class FulfillmentRequestRecord {
  const FulfillmentRequestRecord({
    required this.remoteRequestId,
    this.uniseerrRequestId,
    required this.providerId,
    required this.externalId,
    required this.title,
    required this.requestedBy,
    this.requestedByUserId,
    required this.status,
    required this.progressPercent,
    required this.stage,
    this.message,
    this.error,
    this.libraryExternalId,
    this.downloadClient,
    this.downloadId,
    required this.isAdult,
    required this.createdAt,
    required this.updatedAt,
  });

  final String remoteRequestId;
  final int? uniseerrRequestId;
  final String providerId;
  final String externalId;
  final String title;
  final String requestedBy;
  final int? requestedByUserId;
  final String status;
  final double progressPercent;
  final String stage;
  final String? message;
  final String? error;
  final String? libraryExternalId;
  final String? downloadClient;
  final String? downloadId;
  final bool isAdult;
  final String createdAt;
  final String updatedAt;

  FulfillmentJobStatus toJobStatus() => FulfillmentJobStatus(
    remoteRequestId: remoteRequestId,
    status: status,
    progressPercent: progressPercent,
    stage: stage,
    message: message,
    error: error,
    libraryExternalId: libraryExternalId,
    updatedAt: updatedAt,
  );
}

/// Persistent background job queue row.
@immutable
final class JobRecord {
  const JobRecord({
    required this.id,
    required this.jobType,
    required this.payload,
    required this.status,
    required this.attempts,
    required this.maxAttempts,
    required this.nextRunAt,
    this.lastError,
    required this.createdAt,
    required this.updatedAt,
  });

  final int id;
  final String jobType;
  final Map<String, Object?> payload;
  final String status;
  final int attempts;
  final int maxAttempts;
  final DateTime nextRunAt;
  final String? lastError;
  final String createdAt;
  final String updatedAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'jobType': jobType,
    'payload': payload,
    'status': status,
    'attempts': attempts,
    'maxAttempts': maxAttempts,
    'nextRunAt': nextRunAt.toUtc().toIso8601String(),
    if (lastError != null) 'lastError': lastError,
    'createdAt': createdAt,
    'updatedAt': updatedAt,
  };
}
