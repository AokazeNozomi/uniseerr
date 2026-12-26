import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:unisource/unisource.dart';

final RegExp _fingerprintHexPattern = RegExp(r'^[0-9a-f]{64}$');

/// Builds the canonical trust key [Uri] used for staged artifacts without an
/// external repository URL.
Uri stagedArtifactTrustKey(String ecosystem, String artifactId) =>
    Uri(scheme: ecosystem, pathSegments: <String>[artifactId]);

/// Fail-closed [UnisourceTrustGate] pinning exact lowercase SHA-256 digests
/// (artifact digests or repository signing-key fingerprints) per
/// `(ecosystem, trustKey)` and verifying them in constant time.
final class DigestPinnedTrustGate implements UnisourceTrustGate {
  DigestPinnedTrustGate();

  final Map<String, Set<String>> _approvedByScope = <String, Set<String>>{};

  /// Approves [fingerprint] for `(ecosystem, trustKey)`.
  void approve(String ecosystem, Uri trustKey, String fingerprint) {
    final normalized = _normalizeFingerprint(fingerprint);
    if (normalized == null) {
      throw const ValidationError(
        'Trust fingerprint must be a 64-character hexadecimal SHA-256 digest.',
      );
    }
    final scopeKey = _scopeKey(ecosystem, trustKey);
    (_approvedByScope[scopeKey] ??= <String>{}).add(normalized);
  }

  /// Revokes approval for [fingerprint] (or all approvals for the scope if
  /// [fingerprint] is omitted).
  void revoke(String ecosystem, Uri trustKey, [String? fingerprint]) {
    final scopeKey = _scopeKey(ecosystem, trustKey);
    if (fingerprint == null) {
      _approvedByScope.remove(scopeKey);
      return;
    }
    final normalized = _normalizeFingerprint(fingerprint);
    if (normalized == null) {
      return;
    }
    final approved = _approvedByScope[scopeKey];
    approved?.remove(normalized);
    if (approved != null && approved.isEmpty) {
      _approvedByScope.remove(scopeKey);
    }
  }

  /// Clears all approved fingerprints.
  void clear() {
    _approvedByScope.clear();
  }

  @override
  Future<TrustFailure?> check(
    String ecosystem,
    Uri trustKey,
    String fingerprint,
  ) async {
    final candidate = _normalizeFingerprint(fingerprint);
    if (candidate == null) {
      return const TrustFailure(
        TrustFailureReason.refused,
        'Fingerprint is not a valid 64-character hexadecimal SHA-256 digest.',
      );
    }
    final approved = _approvedByScope[_scopeKey(ecosystem, trustKey)];
    if (approved == null || approved.isEmpty) {
      return TrustFailure(
        TrustFailureReason.firstSeen,
        'No trust approval recorded for $ecosystem at $trustKey.',
      );
    }
    var matched = false;
    for (final pinned in approved) {
      if (constantTimeEqualsString(candidate, pinned)) {
        matched = true;
      }
    }
    if (!matched) {
      return TrustFailure(
        TrustFailureReason.changed,
        'Fingerprint mismatch for $ecosystem at $trustKey.',
      );
    }
    return null;
  }

  static String _scopeKey(String ecosystem, Uri trustKey) =>
      '${ecosystem.trim().toLowerCase()}|$trustKey';

  static String? _normalizeFingerprint(String raw) {
    final trimmed = raw.trim().toLowerCase();
    final shaMarkerIndex = trimmed.lastIndexOf(':sha256:');
    final candidate = shaMarkerIndex >= 0
        ? trimmed.substring(shaMarkerIndex + ':sha256:'.length)
        : trimmed.replaceAll(':', '');
    return _fingerprintHexPattern.hasMatch(candidate) ? candidate : null;
  }
}

/// Mandatory host-side SHA-256 [UnisourceTrustGate] wrapper around
/// `AidokuUnisourceLoader`.
///
/// Computes `sha256(bytes)` and checks [trust] BEFORE delegating to
/// `inner.openArtifact`, failing closed on untrusted or altered digests.
final class TrustedAidokuLoader extends UnisourceLoader {
  TrustedAidokuLoader({
    required this.inner,
    required this.trust,
    super.cache,
    super.settingsFor,
    super.onSettings,
  });

  final UnisourceLoader inner;
  final UnisourceTrustGate trust;

  @override
  String get ecosystem => 'aidoku';

  @override
  Future<List<UnisourceCatalogEntry>> fetchCatalogs(
    List<String> repositoryUrls, {
    void Function(String warning)? onWarning,
    CancellationToken? cancel,
  }) =>
      inner.fetchCatalogs(repositoryUrls, onWarning: onWarning, cancel: cancel);

  @override
  Future<SourceOutcome<Uint8List>> downloadArtifact(
    UnisourceCatalogEntry entry, {
    CancellationToken? cancel,
  }) => inner.downloadArtifact(entry, cancel: cancel);

  @override
  Future<SourceOutcome<List<UnisourceSession>>> openArtifact(
    UnisourceCatalogEntry entry,
    Uint8List bytes,
    SettingsSnapshot settings, {
    CancellationToken? cancel,
  }) async {
    final digest = sha256.convert(bytes).toString().toLowerCase();
    final trustKey = _trustKeyFor(entry);
    final refused = await trust.check(ecosystem, trustKey, digest);
    if (refused != null) {
      return SourceFailed<List<UnisourceSession>>(refused);
    }
    return inner.openArtifact(entry, bytes, settings, cancel: cancel);
  }

  static Uri _trustKeyFor(UnisourceCatalogEntry entry) {
    final repoUrl = entry.repositoryUrl;
    if (repoUrl != null && repoUrl.isNotEmpty) {
      final parsed = Uri.tryParse(repoUrl);
      if (parsed != null && parsed.hasScheme && parsed.host.isNotEmpty) {
        return parsed;
      }
    }
    return stagedArtifactTrustKey('aidoku', entry.id);
  }
}
