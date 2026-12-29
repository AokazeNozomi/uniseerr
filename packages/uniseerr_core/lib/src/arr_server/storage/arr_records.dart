import 'package:meta/meta.dart';

import '../../fulfillment/fulfillment_models.dart';

/// Persisted Fulfillment Protocol v1 request record shared by Inkarr and
/// Phonarr.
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
    title: title,
    status: status,
    progressPercent: progressPercent,
    stage: stage,
    message: message,
    error: error,
    libraryExternalId: libraryExternalId,
    isAdult: isAdult,
    updatedAt: updatedAt,
  );
}

/// Persistent background job queue row shared by Inkarr and Phonarr.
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

final RegExp _workCodePattern = RegExp(
  r'(?<![A-Za-z0-9])[RBV]J\d{6,8}(?![A-Za-z0-9])',
);

/// Extracts an uppercase `RJ`/`BJ`/`VJ` work code from [input], if present.
String? extractWorkCode(String input) =>
    _workCodePattern.firstMatch(input.toUpperCase())?.group(0);

/// TrustGate lifecycle state for an installed extension artifact shared by
/// Inkarr and Phonarr.
enum ExtensionStatus {
  pendingApproval('pending_approval'),
  approved('approved'),
  digestChanged('digest_changed'),
  disabled('disabled');

  const ExtensionStatus(this.wireValue);

  final String wireValue;

  /// Parses a wire-format extension status, throwing [FormatException] on
  /// unknown values.
  static ExtensionStatus fromWireValue(String raw) {
    for (final status in ExtensionStatus.values) {
      if (status.wireValue == raw) {
        return status;
      }
    }
    throw FormatException('Unknown ExtensionStatus: "$raw".');
  }
}

const Set<String> _adultContentRatings = <String>{
  'nsfw',
  'explicit',
  'erotica',
  'adult',
  '18+',
  'r18',
  'mature',
};

/// Returns `true` when [rating] indicates adult or explicit content.
bool isAdultContentRating(String rating) =>
    _adultContentRatings.contains(rating.trim().toLowerCase());
