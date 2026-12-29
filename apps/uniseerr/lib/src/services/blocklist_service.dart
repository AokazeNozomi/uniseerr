import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/adult_policy.dart';
import '../domain/media_identity.dart';
import '../storage/blocklist_repository.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'cover_store.dart';
import 'portal_serializers.dart';

/// Manages admin-curated title blocklist entries with strict [AdultPolicy]
/// hiding and monotonic ratcheting.
class BlocklistService {
  BlocklistService({
    required this.database,
    required this.coverStore,
    DateTime Function()? clock,
  }) : _repository = BlocklistRepository(database.manager),
       _clock = clock ?? DateTime.now;

  static const int maxReasonLength = 500;

  final UniseerrDatabase database;
  final CoverStore coverStore;
  final BlocklistRepository _repository;
  final DateTime Function() _clock;

  /// Returns `true` when [mediaId] is currently present on the blocklist.
  bool isBlocklisted(CanonicalMediaId mediaId) =>
      _repository.isBlocklisted(mediaId);

  /// Lists blocklisted titles visible under [AdultPolicy].
  List<Map<String, Object?>> listItems({
    required UserRecord viewer,
    required bool serverAllowAdult,
    String? query,
  }) {
    final effectiveAllowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: viewer.allowAdult,
    );
    final rows = _repository.listItems(
      allowAdult: effectiveAllowAdult,
      query: query,
    );
    final userCache = <int, UserRecord?>{};
    final results = <Map<String, Object?>>[];
    for (final record in rows) {
      final effectiveIsAdult = _resolveAdult(record.mediaId, record.isAdult);
      if (effectiveIsAdult && !record.isAdult) {
        _repository.ratchetItemAdult(record.mediaId);
        coverStore.ratchetCanonicalMediaAdult(record.mediaId);
      }
      if (!AdultPolicy.canView(
        isAdult: effectiveIsAdult,
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: viewer.allowAdult,
      )) {
        continue;
      }
      results.add(
        _serializeItem(
          record,
          effectiveIsAdult: effectiveIsAdult,
          userCache: userCache,
        ),
      );
    }
    return results;
  }

  /// Adds or updates a blocklisted title. Admin only.
  Map<String, Object?> addItem({
    required UserRecord admin,
    required bool serverAllowAdult,
    required Map<String, Object?> payload,
  }) {
    if (admin.role != UserRole.admin) {
      throw const ForbiddenError('Administrator privileges required.');
    }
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
    final reason = _validateOptionalReason(payload);

    final mediaId = CanonicalMediaId(
      mediaType: mediaType,
      providerId: providerId,
      externalId: externalId,
    );
    final existing = _repository.getItem(mediaId);
    final effectiveIsAdult = _resolveAdult(
      mediaId,
      rawIsAdult || (existing?.isAdult ?? false),
    );
    if (!AdultPolicy.canView(
      isAdult: effectiveIsAdult,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: admin.allowAdult,
    )) {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }
    if (effectiveIsAdult) {
      coverStore.ratchetCanonicalMediaAdult(mediaId);
    }
    final saved = _repository.upsertItem(
      mediaId: mediaId,
      title: title,
      isAdult: effectiveIsAdult,
      reason: reason,
      blockedByUserId: admin.id,
      now: _clock(),
    );
    return _serializeItem(
      saved,
      effectiveIsAdult: effectiveIsAdult,
      userCache: <int, UserRecord?>{admin.id: admin},
    );
  }

  /// Removes a blocklisted title. Admin only.
  void removeItem({
    required UserRecord admin,
    required bool serverAllowAdult,
    required CanonicalMediaId mediaId,
  }) {
    if (admin.role != UserRole.admin) {
      throw const ForbiddenError('Administrator privileges required.');
    }
    final existing = _repository.getItem(mediaId);
    if (existing == null) {
      throw NotFoundError('Blocklist entry ${mediaId.key} was not found.');
    }
    final effectiveIsAdult = _resolveAdult(mediaId, existing.isAdult);
    if (effectiveIsAdult && !existing.isAdult) {
      _repository.ratchetItemAdult(mediaId);
      coverStore.ratchetCanonicalMediaAdult(mediaId);
    }
    if (!AdultPolicy.canView(
      isAdult: effectiveIsAdult,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: admin.allowAdult,
    )) {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }
    final deleted = _repository.deleteItem(mediaId);
    if (!deleted) {
      throw NotFoundError('Blocklist entry ${mediaId.key} was not found.');
    }
  }

  bool _resolveAdult(CanonicalMediaId mediaId, bool baseIsAdult) {
    return baseIsAdult ||
        database.hasAdultRequestForMedia(mediaId) ||
        (database.getLibraryItem(mediaId)?.isAdult ?? false) ||
        coverStore.isCanonicalMediaAdult(mediaId);
  }

  Map<String, Object?> _serializeItem(
    BlocklistItemRecord record, {
    required bool effectiveIsAdult,
    required Map<int, UserRecord?> userCache,
  }) {
    final blockedBy = record.blockedByUserId == null
        ? null
        : userCache.putIfAbsent(
            record.blockedByUserId!,
            () => database.getUserById(record.blockedByUserId!),
          );
    return <String, Object?>{
      'mediaType': record.mediaType.wireValue,
      'providerId': record.providerId,
      'externalId': record.externalId,
      'title': record.title,
      'isAdult': effectiveIsAdult,
      if (record.reason != null) 'reason': record.reason,
      if (record.blockedByUserId != null)
        'blockedByUserId': '${record.blockedByUserId}',
      if (blockedBy != null) 'blockedByUsername': blockedBy.username,
      'createdAt': record.createdAt.toUtc().toIso8601String(),
    };
  }

  static String? _validateOptionalReason(Map<String, Object?> payload) {
    if (!payload.containsKey('reason') || payload['reason'] == null) {
      return null;
    }
    final raw = payload['reason'];
    if (raw is! String) {
      throw const ValidationError('Field "reason" must be a string or null.');
    }
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    if (trimmed.length > maxReasonLength) {
      throw const ValidationError(
        'Field "reason" must be $maxReasonLength characters or fewer.',
      );
    }
    return trimmed;
  }
}
