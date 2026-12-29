import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/notification_client.dart';
import '../domain/adult_policy.dart';
import '../domain/media_identity.dart';
import '../storage/issue_repository.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'cover_store.dart';
import 'notification_service.dart';
import 'portal_serializers.dart';

/// Handles media issue reporting, comment threads, admin resolution/reopening,
/// monotonic `AdultPolicy` ratcheting, and adult-isolated notifications.
class IssueService {
  IssueService({
    required this.database,
    required this.coverStore,
    required this.notificationService,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  static const int maxMessageLength = 2000;
  static const int defaultIssuesPageLimit = 100;
  static const int maxIssuesPageLimit = 200;

  final UniseerrDatabase database;
  final CoverStore coverStore;
  final NotificationService notificationService;
  final DateTime Function() _clock;

  IssueRepository get _repository => database.issues;

  /// Lists a paginated slice of visible issues enforcing RBAC ownership,
  /// [AdultPolicy], and post-ratchet retry so pages do not shrink below
  /// [limit].
  Map<String, Object?> listIssues({
    required UserRecord viewer,
    required bool serverAllowAdult,
    String? statusRaw,
    String? issueTypeRaw,
    String? query,
    int limit = defaultIssuesPageLimit,
    int offset = 0,
  }) {
    if (limit < 1 || limit > maxIssuesPageLimit) {
      throw const ValidationError(
        'Query parameter "limit" must be an integer between 1 and $maxIssuesPageLimit.',
      );
    }
    if (offset < 0) {
      throw const ValidationError(
        'Query parameter "offset" must be a non-negative integer.',
      );
    }
    final statusFilter = statusRaw != null && statusRaw.trim().isNotEmpty
        ? _parseIssueStatus(statusRaw)
        : null;
    final typeFilter = issueTypeRaw != null && issueTypeRaw.trim().isNotEmpty
        ? _parseIssueType(issueTypeRaw)
        : null;
    final effectiveAllowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: viewer.allowAdult,
    );
    final createdByUserId = viewer.role == UserRole.admin ? null : viewer.id;
    while (true) {
      final total = _repository.countIssues(
        allowAdult: effectiveAllowAdult,
        createdByUserId: createdByUserId,
        status: statusFilter,
        issueType: typeFilter,
        query: query,
      );
      final rows = _repository.listIssues(
        allowAdult: effectiveAllowAdult,
        createdByUserId: createdByUserId,
        status: statusFilter,
        issueType: typeFilter,
        query: query,
        limit: limit,
        offset: offset,
      );
      final mediaIds = rows
          .map((record) => record.mediaId)
          .toList(growable: false);
      final libraryById = database.library.getLibraryItemsByIds(mediaIds);
      final adultRequestIds = database.requests.findAdultRequestMediaIds(
        mediaIds,
      );
      final instancesById = database.instances.getInstancesByIds(
        coverStore.instanceIdsForMediaIds(mediaIds),
      );
      final visibleRecords = <({MediaIssueRecord record, bool isAdult})>[];
      var ratchetedAny = false;
      for (final record in rows) {
        final effectiveIsAdult =
            record.isAdult ||
            adultRequestIds.contains(record.mediaId) ||
            (libraryById[record.mediaId]?.isAdult ?? false) ||
            coverStore.isMediaAdult(
              record.mediaId,
              instancesById: instancesById,
            );
        var current = record;
        if (effectiveIsAdult && !record.isAdult) {
          _repository.ratchetIssueAdult(record.id, now: _clock());
          coverStore.ratchetCanonicalMediaAdult(record.mediaId);
          ratchetedAny = true;
          if (effectiveAllowAdult) {
            current = _repository.getIssueById(record.id) ?? record;
          }
        }
        if (!AdultPolicy.canView(
          isAdult: effectiveIsAdult,
          serverAllowAdult: serverAllowAdult,
          userAllowAdult: viewer.allowAdult,
        )) {
          continue;
        }
        visibleRecords.add((record: current, isAdult: effectiveIsAdult));
      }
      if (!effectiveAllowAdult && ratchetedAny) {
        continue;
      }
      final commentCounts = _repository.countCommentsByIssueIds(
        visibleRecords.map((entry) => entry.record.id).toList(growable: false),
      );
      final usersById = database.users.getUsersByIds(<int>{
        for (final entry in visibleRecords) ...<int>[
          ?entry.record.createdByUserId,
          ?entry.record.resolvedByUserId,
        ],
      });
      final visible = visibleRecords
          .map(
            (entry) => _serializeIssue(
              entry.record,
              effectiveIsAdult: entry.isAdult,
              commentCount: commentCounts[entry.record.id] ?? 0,
              usersById: usersById,
            ),
          )
          .toList(growable: false);
      return <String, Object?>{
        'items': visible,
        'total': total,
        'limit': limit,
        'offset': offset,
        'hasMore': (offset + rows.length) < total,
      };
    }
  }

  /// Creates an issue and its initial comment inside a single transaction.
  Future<Map<String, Object?>> createIssue({
    required UserRecord reporter,
    required bool serverAllowAdult,
    required Map<String, Object?> payload,
  }) async {
    final mediaType = PortalSerializers.parseMediaType(
      PortalSerializers.requireString(payload, 'mediaType'),
    );
    final providerId = PortalSerializers.requireString(
      payload,
      'providerId',
    ).toLowerCase();
    final externalId = PortalSerializers.requireString(payload, 'externalId');
    final title = PortalSerializers.requireString(payload, 'title');
    final rawIsAdult = payload['isAdult'];
    if (rawIsAdult is! bool) {
      throw const ValidationError(
        'Field "isAdult" must be explicitly supplied as a boolean.',
      );
    }
    final issueType = _parseIssueType(
      PortalSerializers.requireString(payload, 'issueType'),
    );
    final problemSeason = _parseOptionalPositiveInt(payload, 'problemSeason');
    final problemEpisode = _parseOptionalPositiveInt(payload, 'problemEpisode');
    final message = _validateMessage(payload['message']);

    final mediaId = CanonicalMediaId(
      mediaType: mediaType,
      providerId: providerId,
      externalId: externalId,
    );
    final effectiveIsAdult =
        rawIsAdult || coverStore.isCanonicalMediaAdult(mediaId);

    if (!AdultPolicy.canView(
      isAdult: effectiveIsAdult,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: reporter.allowAdult,
    )) {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }
    if (effectiveIsAdult) {
      coverStore.ratchetCanonicalMediaAdult(mediaId);
    }

    final created = _repository.createIssueWithComment(
      mediaId: mediaId,
      title: title,
      isAdult: effectiveIsAdult,
      issueType: issueType,
      problemSeason: problemSeason,
      problemEpisode: problemEpisode,
      createdByUserId: reporter.id,
      message: message,
      now: _clock(),
    );

    await notificationService.send(
      NotificationEvent(
        eventType: 'issue_created',
        title: 'New ${issueType.wireValue} issue: ${created.issue.title}',
        message: 'Reported by ${reporter.username}: $message',
        isAdult: effectiveIsAdult,
        mediaType: created.issue.mediaType,
        timestamp: _clock(),
      ),
    );

    final usersById = <int, UserRecord>{reporter.id: reporter};
    return _serializeIssue(
      created.issue,
      effectiveIsAdult: effectiveIsAdult,
      commentCount: 1,
      comments: <Map<String, Object?>>[
        _serializeComment(created.comment, usersById: usersById),
      ],
      usersById: usersById,
    );
  }

  /// Fetches a single issue and its chronological comments.
  Map<String, Object?> getIssue({
    required UserRecord viewer,
    required bool serverAllowAdult,
    required int issueId,
  }) {
    final existing = _repository.getIssueById(issueId);
    if (existing == null) {
      throw NotFoundError('Issue $issueId was not found.');
    }
    final ratcheted = _enforceIssueAdultPolicy(
      existing,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: viewer.allowAdult,
    );
    if (viewer.role != UserRole.admin &&
        ratcheted.issue.createdByUserId != viewer.id) {
      throw const ForbiddenError('You can only view your own issues.');
    }
    final comments = _repository.listCommentsForIssue(issueId);
    final usersById = database.users.getUsersByIds(<int>{
      ?ratcheted.issue.createdByUserId,
      ?ratcheted.issue.resolvedByUserId,
      for (final comment in comments) ?comment.userId,
    });
    return _serializeIssue(
      ratcheted.issue,
      effectiveIsAdult: ratcheted.isAdult,
      commentCount: comments.length,
      comments: comments
          .map((comment) => _serializeComment(comment, usersById: usersById))
          .toList(growable: false),
      usersById: usersById,
    );
  }

  /// Appends a comment to an issue owned by [actor] (or any issue for admins).
  Future<Map<String, Object?>> addComment({
    required UserRecord actor,
    required bool serverAllowAdult,
    required int issueId,
    required Map<String, Object?> payload,
  }) async {
    final existing = _repository.getIssueById(issueId);
    if (existing == null) {
      throw NotFoundError('Issue $issueId was not found.');
    }
    final ratcheted = _enforceIssueAdultPolicy(
      existing,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: actor.allowAdult,
    );
    if (actor.role != UserRole.admin &&
        ratcheted.issue.createdByUserId != actor.id) {
      throw const ForbiddenError('You can only comment on your own issues.');
    }
    final message = _validateMessage(payload['message']);
    final added = _repository.addComment(
      issueId: issueId,
      userId: actor.id,
      message: message,
      now: _clock(),
    );

    await notificationService.send(
      NotificationEvent(
        eventType: 'issue_comment',
        title: 'Issue comment: ${added.issue.title}',
        message: '${actor.username}: $message',
        isAdult: ratcheted.isAdult,
        mediaType: added.issue.mediaType,
        timestamp: _clock(),
      ),
    );

    final usersById = <int, UserRecord>{actor.id: actor};
    return _serializeComment(added.comment, usersById: usersById);
  }

  /// Transitions an issue between `open` and `resolved`. Admin only.
  Future<Map<String, Object?>> updateIssueStatus({
    required UserRecord admin,
    required bool serverAllowAdult,
    required int issueId,
    required Map<String, Object?> payload,
  }) async {
    if (admin.role != UserRole.admin) {
      throw const ForbiddenError('Administrator privileges required.');
    }
    final existing = _repository.getIssueById(issueId);
    if (existing == null) {
      throw NotFoundError('Issue $issueId was not found.');
    }
    final ratcheted = _enforceIssueAdultPolicy(
      existing,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: admin.allowAdult,
    );
    final nextStatus = _parseIssueStatus(
      PortalSerializers.requireString(payload, 'status'),
    );
    final result = _repository.updateStatus(
      issueId: issueId,
      status: nextStatus,
      actorUserId: admin.id,
      now: _clock(),
    );

    if (result.changed && nextStatus == IssueStatus.resolved) {
      await notificationService.send(
        NotificationEvent(
          eventType: 'issue_resolved',
          title: 'Issue resolved: ${result.issue.title}',
          message: 'Resolved by ${admin.username}.',
          isAdult: ratcheted.isAdult,
          mediaType: result.issue.mediaType,
          timestamp: _clock(),
        ),
      );
    }

    final counts = _repository.countCommentsByIssueIds(<int>[issueId]);
    final usersById = database.users.getUsersByIds(<int>{
      admin.id,
      ?result.issue.createdByUserId,
      ?result.issue.resolvedByUserId,
    });
    return _serializeIssue(
      result.issue,
      effectiveIsAdult: ratcheted.isAdult,
      commentCount: counts[issueId] ?? 0,
      usersById: usersById,
    );
  }

  /// Deletes an issue and cascades its comments. Admin only.
  void deleteIssue({
    required UserRecord admin,
    required bool serverAllowAdult,
    required int issueId,
  }) {
    if (admin.role != UserRole.admin) {
      throw const ForbiddenError('Administrator privileges required.');
    }
    final existing = _repository.getIssueById(issueId);
    if (existing == null) {
      throw NotFoundError('Issue $issueId was not found.');
    }
    _enforceIssueAdultPolicy(
      existing,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: admin.allowAdult,
    );
    final deleted = _repository.deleteIssue(issueId);
    if (!deleted) {
      throw NotFoundError('Issue $issueId was not found.');
    }
  }

  bool _resolveIssueAdult(MediaIssueRecord record) {
    return record.isAdult || coverStore.isCanonicalMediaAdult(record.mediaId);
  }

  ({MediaIssueRecord issue, bool isAdult}) _enforceIssueAdultPolicy(
    MediaIssueRecord record, {
    required bool serverAllowAdult,
    required bool userAllowAdult,
  }) {
    final effectiveIsAdult = _resolveIssueAdult(record);
    var current = record;
    if (effectiveIsAdult && !record.isAdult) {
      _repository.ratchetIssueAdult(record.id, now: _clock());
      coverStore.ratchetCanonicalMediaAdult(record.mediaId);
      current = _repository.getIssueById(record.id) ?? record;
    }
    if (!AdultPolicy.canView(
      isAdult: effectiveIsAdult,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    )) {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }
    return (issue: current, isAdult: effectiveIsAdult);
  }

  Map<String, Object?> _serializeIssue(
    MediaIssueRecord record, {
    required bool effectiveIsAdult,
    int? commentCount,
    List<Map<String, Object?>>? comments,
    required Map<int, UserRecord> usersById,
  }) {
    final createdBy = record.createdByUserId == null
        ? null
        : usersById[record.createdByUserId!];
    final resolvedBy = record.resolvedByUserId == null
        ? null
        : usersById[record.resolvedByUserId!];
    return <String, Object?>{
      'id': '${record.id}',
      'mediaType': record.mediaType.wireValue,
      'providerId': record.providerId,
      'externalId': record.externalId,
      'title': record.title,
      'isAdult': effectiveIsAdult,
      'issueType': record.issueType.wireValue,
      'status': record.status.wireValue,
      if (record.problemSeason != null) 'problemSeason': record.problemSeason,
      if (record.problemEpisode != null)
        'problemEpisode': record.problemEpisode,
      if (record.createdByUserId != null)
        'createdByUserId': '${record.createdByUserId}',
      if (createdBy != null) 'createdByUsername': createdBy.username,
      if (record.resolvedByUserId != null)
        'resolvedByUserId': '${record.resolvedByUserId}',
      if (resolvedBy != null) 'resolvedByUsername': resolvedBy.username,
      'commentCount': ?commentCount,
      'comments': ?comments,
      'createdAt': record.createdAt.toUtc().toIso8601String(),
      'updatedAt': record.updatedAt.toUtc().toIso8601String(),
      if (record.resolvedAt != null)
        'resolvedAt': record.resolvedAt!.toUtc().toIso8601String(),
    };
  }

  Map<String, Object?> _serializeComment(
    MediaIssueCommentRecord comment, {
    required Map<int, UserRecord> usersById,
  }) {
    final user = comment.userId == null ? null : usersById[comment.userId!];
    return <String, Object?>{
      'id': '${comment.id}',
      'issueId': '${comment.issueId}',
      if (comment.userId != null) 'userId': '${comment.userId}',
      if (user != null) 'username': user.username,
      if (user != null) 'displayName': user.displayName,
      'message': comment.message,
      'createdAt': comment.createdAt.toUtc().toIso8601String(),
    };
  }

  static IssueType _parseIssueType(String rawValue) {
    try {
      return IssueType.parse(rawValue);
    } on FormatException catch (error) {
      throw ValidationError(error.message);
    }
  }

  static IssueStatus _parseIssueStatus(String rawValue) {
    try {
      return IssueStatus.parse(rawValue);
    } on FormatException catch (error) {
      throw ValidationError(error.message);
    }
  }

  static String _validateMessage(Object? rawValue) {
    if (rawValue is! String) {
      throw const ValidationError('Field "message" must be a string.');
    }
    final trimmed = rawValue.trim();
    if (trimmed.isEmpty) {
      throw const ValidationError('Field "message" must not be empty.');
    }
    if (trimmed.length > maxMessageLength) {
      throw const ValidationError(
        'Field "message" must be $maxMessageLength characters or fewer.',
      );
    }
    return trimmed;
  }

  static int? _parseOptionalPositiveInt(
    Map<String, Object?> payload,
    String key,
  ) {
    if (!payload.containsKey(key) || payload[key] == null) {
      return null;
    }
    final raw = payload[key];
    if (raw is! int || raw <= 0) {
      throw ValidationError('Field "$key" must be a positive integer.');
    }
    return raw;
  }
}
