import 'package:meta/meta.dart';

import '../fulfillment/fulfillment_models.dart';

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
    status: status,
    progressPercent: progressPercent,
    stage: stage,
    message: message,
    error: error,
    libraryExternalId: libraryExternalId,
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
