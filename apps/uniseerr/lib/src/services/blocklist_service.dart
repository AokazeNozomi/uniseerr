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
  }) : _clock = clock ?? DateTime.now;

  static const int maxReasonLength = 500;
  static const int defaultBlocklistPageLimit = 100;
  static const int maxBlocklistPageLimit = 200;

  final UniseerrDatabase database;
  final CoverStore coverStore;
  final DateTime Function() _clock;

  BlocklistRepository get _repository => database.blocklist;

  /// Returns `true` when [mediaId] is currently present on the blocklist.
  bool isBlocklisted(CanonicalMediaId mediaId) =>
      _repository.isBlocklisted(mediaId);

  /// Returns the subset of [mediaIds] currently present on the blocklist.
  Set<CanonicalMediaId> findBlocklistedMediaIds(
    Iterable<CanonicalMediaId> mediaIds,
  ) => _repository.findBlocklistedMediaIds(mediaIds);

  /// Lists a paginated slice of blocklisted titles visible under [AdultPolicy],
  /// retrying after any read-time adult ratchet so pages do not shrink below
  /// [limit].
  Map<String, Object?> listItems({
    required UserRecord viewer,
    required bool serverAllowAdult,
    String? query,
    int limit = defaultBlocklistPageLimit,
    int offset = 0,
  }) {
    if (limit < 1 || limit > maxBlocklistPageLimit) {
      throw const ValidationError(
        'Query parameter "limit" must be an integer between 1 and $maxBlocklistPageLimit.',
      );
    }
    if (offset < 0) {
      throw const ValidationError(
        'Query parameter "offset" must be a non-negative integer.',
      );
    }
    final effectiveAllowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: viewer.allowAdult,
    );
    while (true) {
      final total = _repository.countItems(
        allowAdult: effectiveAllowAdult,
        query: query,
      );
      final rows = _repository.listItems(
        allowAdult: effectiveAllowAdult,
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
      final usersById = database.users.getUsersByIds(
        rows.map((record) => record.blockedByUserId).whereType<int>(),
      );
      final results = <Map<String, Object?>>[];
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
        if (effectiveIsAdult && !record.isAdult) {
          _repository.ratchetItemAdult(record.mediaId);
          coverStore.ratchetCanonicalMediaAdult(record.mediaId);
          ratchetedAny = true;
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
            usersById: usersById,
          ),
        );
      }
      if (!effectiveAllowAdult && ratchetedAny) {
        continue;
      }
      return <String, Object?>{
        'items': results,
        'total': total,
        'limit': limit,
        'offset': offset,
        'hasMore': (offset + rows.length) < total,
      };
    }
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
      usersById: <int, UserRecord>{admin.id: admin},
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
    return baseIsAdult || coverStore.isCanonicalMediaAdult(mediaId);
  }

  Map<String, Object?> _serializeItem(
    BlocklistItemRecord record, {
    required bool effectiveIsAdult,
    required Map<int, UserRecord> usersById,
  }) {
    final blockedBy = record.blockedByUserId == null
        ? null
        : usersById[record.blockedByUserId!];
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
