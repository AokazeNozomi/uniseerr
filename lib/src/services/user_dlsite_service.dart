import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;
import 'package:uniseerr_dlsite/uniseerr_dlsite.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import '../domain/media_identity.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'cover_store.dart';
import 'integration_service.dart';

/// Manages per-user `0600` DLsite cookie storage, read-only purchased library
/// browsing, and synchronization/revocation across enabled Inkarr and Phonarr
/// instances without ever logging or returning raw cookie values.
class UserDlsiteService {
  UserDlsiteService({
    required this.configDir,
    required this.database,
    required this.integrationService,
    required this.coverStore,
    http.Client? dlsiteHttpClient,
    SecretRedactor? redactor,
    DateTime Function()? clock,
  }) : _dlsiteHttpClient =
           dlsiteHttpClient ?? PublicHttpClient(httpsOnly: true),
       _ownsHttpClient = dlsiteHttpClient == null,
       redactor = redactor ?? SecretRedactor(),
       _clock = clock ?? DateTime.now;

  final String configDir;
  final UniseerrDatabase database;
  final IntegrationService integrationService;
  final CoverStore coverStore;
  final http.Client _dlsiteHttpClient;
  final bool _ownsHttpClient;
  final SecretRedactor redactor;
  final DateTime Function() _clock;

  final Map<int, List<Map<String, Object?>>> _lastSyncResults =
      <int, List<Map<String, Object?>>>{};

  /// Returns the cookie store scoped exclusively to [userId].
  DLsiteCookieStore cookieStoreForUser(int userId) {
    final filePath = path.join(
      configDir,
      'dlsite_cookies',
      'user_$userId.json',
    );
    return DLsiteCookieStore(File(filePath), clock: _clock);
  }

  /// Returns non-secret DLsite session status for [userId], filtering target
  /// instances according to [allowAdult].
  Future<Map<String, Object?>> getSessionStatus(
    int userId, {
    required bool allowAdult,
  }) async {
    final store = cookieStoreForUser(userId);
    final cookies = await store.load();
    final connected = cookies.isNotEmpty;
    DateTime? updatedAt;
    if (connected && await store.file.exists()) {
      updatedAt = (await store.file.stat()).modified.toUtc();
    }
    final allowedTargets = _enabledDlsiteTargets(allowAdult: allowAdult);
    final allowedIds = allowedTargets.map((instance) => instance.id).toSet();
    final cachedResults = _lastSyncResults[userId];
    final syncedInstances = cachedResults != null
        ? cachedResults
              .where((entry) => allowedIds.contains(entry['instanceId']))
              .toList(growable: false)
        : _buildDefaultSyncList(allowedTargets);
    return <String, Object?>{
      'connected': connected,
      if (connected) 'cookieHint': '${cookies.length} DLsite cookies stored',
      if (updatedAt != null) 'updatedAt': updatedAt.toIso8601String(),
      'syncedInstances': syncedInstances,
    };
  }

  /// Parses, validates, persists (`0600`), and pushes [rawCookieInput] for
  /// [userId] to enabled Inkarr and Phonarr instances permitted by
  /// [allowAdult].
  Future<Map<String, Object?>> saveAndSyncSession({
    required int userId,
    required String rawCookieInput,
    required bool allowAdult,
  }) async {
    final cookies = parseCookieHeaderOrNetscapeOrJson(
      rawCookieInput,
      clock: _clock,
    );
    if (cookies.isEmpty) {
      throw const ValidationError(
        'No valid non-expired dlsite.com cookies were found in the supplied input.',
      );
    }

    final store = cookieStoreForUser(userId);
    store.registerWithRedactor(redactor, cookies);
    await store.save(cookies);

    final sessionPayload = <String, Object?>{
      'cookies': cookies.map((cookie) => cookie.toJson()).toList(),
      'updatedAt': _clock().toUtc().toIso8601String(),
    };

    final syncResults = <Map<String, Object?>>[];
    for (final instance in _enabledDlsiteTargets(allowAdult: allowAdult)) {
      final client = integrationService.createFulfillmentClient(instance);
      try {
        await client.syncUserDlsiteSession(
          userId: userId,
          sessionPayload: sessionPayload,
        );
        syncResults.add(<String, Object?>{
          'instanceId': instance.id,
          'instanceName': instance.name,
          'kind': instance.kind.wireValue,
          'synced': true,
          'syncedAt': _clock().toUtc().toIso8601String(),
        });
      } on Object catch (error) {
        syncResults.add(<String, Object?>{
          'instanceId': instance.id,
          'instanceName': instance.name,
          'kind': instance.kind.wireValue,
          'synced': false,
          'message': redactor.redactString(error.toString()),
        });
      } finally {
        client.close();
      }
    }

    _lastSyncResults[userId] = List<Map<String, Object?>>.unmodifiable(
      syncResults,
    );
    return <String, Object?>{
      'connected': true,
      'cookieHint': '${cookies.length} DLsite cookies stored',
      'updatedAt': _clock().toUtc().toIso8601String(),
      'syncedInstances': syncResults,
    };
  }

  /// Removes [userId]'s persisted DLsite cookies and revokes them from all
  /// enabled Inkarr and Phonarr instances.
  Future<List<Map<String, Object?>>> clearAndRevokeSession(int userId) async {
    final store = cookieStoreForUser(userId);
    await store.clear();

    final results = <Map<String, Object?>>[];
    for (final instance in _enabledDlsiteTargets()) {
      final client = integrationService.createFulfillmentClient(instance);
      try {
        await client.clearUserDlsiteSession(userId: userId);
        results.add(<String, Object?>{
          'instanceId': instance.id,
          'instanceName': instance.name,
          'kind': instance.kind.wireValue,
          'synced': true,
          'syncedAt': _clock().toUtc().toIso8601String(),
          'message': 'Session revoked',
        });
      } on Object catch (error) {
        results.add(<String, Object?>{
          'instanceId': instance.id,
          'instanceName': instance.name,
          'kind': instance.kind.wireValue,
          'synced': false,
          'message': redactor.redactString(error.toString()),
        });
      } finally {
        client.close();
      }
    }

    _lastSyncResults.remove(userId);
    return results;
  }

  /// Lists purchased works from the user's DLsite Play library, filtering
  /// adult works strictly through [AdultPolicy].
  Future<List<Map<String, Object?>>> listPurchasedWorks({
    required int userId,
    required bool serverAllowAdult,
    required bool userAllowAdult,
    String? query,
  }) async {
    final store = cookieStoreForUser(userId);
    final cookies = await store.load();
    if (cookies.isEmpty) {
      throw const NotFoundError(
        'No DLsite session cookies are configured for this account.',
      );
    }
    store.registerWithRedactor(redactor, cookies);

    final client = DLsiteClient(
      httpClient: _dlsiteHttpClient,
      secretRedactor: redactor,
      clock: _clock,
    );
    final works = await client.listPurchasedWorks(
      cookies: cookies,
      query: query,
    );

    final results = <Map<String, Object?>>[];
    for (final work in works) {
      final mediaType = _mapMediaType(work.category);
      final canonicalId = CanonicalMediaId(
        mediaType: mediaType,
        providerId: 'dlsite',
        externalId: work.workCode,
      );
      final isAdult =
          _classifyPurchasedWorkIsAdult(work) ||
          coverStore.isCanonicalMediaAdult(canonicalId);
      if (!AdultPolicy.canView(
        isAdult: isAdult,
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: userAllowAdult,
      )) {
        continue;
      }
      final availability = _resolveAvailabilityStatus(
        canonicalId,
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: userAllowAdult,
      );
      final coverUrl = work.coverUrl != null && work.coverUrl!.trim().isNotEmpty
          ? coverStore.registerCover(
              mediaId: canonicalId,
              isAdult: isAdult,
              remoteUrl: work.coverUrl,
            )
          : null;
      results.add(<String, Object?>{
        'workId': work.workCode,
        'title': work.title,
        if (work.circle != null) 'circle': work.circle,
        'mediaType': mediaType.wireValue,
        'coverUrl': ?coverUrl,
        'isAdult': isAdult,
        if (work.purchaseDate != null) 'purchasedAt': work.purchaseDate,
        'availabilityStatus': availability,
      });
    }
    return results;
  }

  /// Writes a redacted diagnostic summary of cookie presence for debugging.
  String describeCookiePresence(int userId) {
    final cookies = cookieStoreForUser(userId).loadSync();
    return jsonEncode(<String, Object?>{
      'userId': userId,
      'connected': cookies.isNotEmpty,
      'count': cookies.length,
    });
  }

  void close() {
    if (_ownsHttpClient) {
      _dlsiteHttpClient.close();
    }
  }

  List<ServiceInstanceRecord> _enabledDlsiteTargets({bool? allowAdult}) {
    final targets = <ServiceInstanceRecord>[
      ...database.listInstances(
        kind: ServiceInstanceKind.inkarr,
        enabled: true,
      ),
      ...database.listInstances(
        kind: ServiceInstanceKind.phonarr,
        enabled: true,
      ),
    ];
    if (allowAdult == null) {
      return targets;
    }
    return targets
        .where((instance) => !instance.isAdult || allowAdult)
        .toList(growable: false);
  }

  List<Map<String, Object?>> _buildDefaultSyncList(
    List<ServiceInstanceRecord> targets,
  ) => targets
      .map(
        (instance) => <String, Object?>{
          'instanceId': instance.id,
          'instanceName': instance.name,
          'kind': instance.kind.wireValue,
          'synced': false,
          'message': 'Pending',
        },
      )
      .toList(growable: false);

  String _resolveAvailabilityStatus(
    CanonicalMediaId id, {
    required bool serverAllowAdult,
    required bool userAllowAdult,
  }) {
    final libraryItem = database.getLibraryItem(id);
    if (libraryItem != null &&
        AdultPolicy.canView(
          isAdult: libraryItem.isAdult,
          serverAllowAdult: serverAllowAdult,
          userAllowAdult: userAllowAdult,
        )) {
      return 'available';
    }
    final activeRequest = database.findActiveRequestForMedia(
      id,
      allowAdult: AdultPolicy.effectiveAllowAdult(
        serverAllowAdult: serverAllowAdult,
        userAllowAdult: userAllowAdult,
      ),
    );
    if (activeRequest != null) {
      return activeRequest.status == RequestStatus.pending
          ? 'pending'
          : 'requested';
    }
    return 'none';
  }

  static bool _classifyPurchasedWorkIsAdult(DLsitePurchasedWork work) {
    final lowerUrl = work.productUrl.toLowerCase();
    // Only known all-ages storefronts are treated as SFW by default; maniax,
    // pro, girls, and unrecognized storefronts fail closed as adult.
    if (lowerUrl.contains('/home/') ||
        lowerUrl.contains('/soft/') ||
        lowerUrl.contains('/eng/')) {
      return false;
    }
    return true;
  }

  static MediaType _mapMediaType(DLsiteMediaCategory category) =>
      switch (category) {
        DLsiteMediaCategory.asmr => MediaType.audio,
        DLsiteMediaCategory.doujinshi => MediaType.manga,
        DLsiteMediaCategory.hova => MediaType.anime,
        DLsiteMediaCategory.other => MediaType.manga,
      };
}
