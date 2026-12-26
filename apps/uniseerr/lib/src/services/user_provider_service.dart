import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;
import 'package:uniseerr_core/uniseerr_core.dart';

import '../domain/media_identity.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'cover_store.dart';
import 'integration_service.dart';
import 'verified_provider_sync.dart';

/// Manages per-user `0600` provider cookie storage, read-only purchased library
/// browsing, and synchronization/revocation across enabled Inkarr and Phonarr
/// instances without ever logging or returning raw cookie values.
class UserProviderService {
  UserProviderService({
    required this.configDir,
    required this.database,
    required this.integrationService,
    required this.coverStore,
    http.Client? providerHttpClient,
    SecretRedactor? redactor,
    DateTime Function()? clock,
  }) : _providerHttpClient =
           providerHttpClient ?? PublicHttpClient(httpsOnly: true),
       _ownsHttpClient = providerHttpClient == null,
       redactor = redactor ?? SecretRedactor(),
       _clock = clock ?? DateTime.now;

  final String configDir;
  final UniseerrDatabase database;
  final IntegrationService integrationService;
  final CoverStore coverStore;
  final http.Client _providerHttpClient;
  final bool _ownsHttpClient;
  final SecretRedactor redactor;
  final DateTime Function() _clock;

  final Map<(int, String), List<Map<String, Object?>>> _lastSyncResults =
      <(int, String), List<Map<String, Object?>>>{};

  late final ProviderSession sessions = ProviderSession(
    cookiesDirectory: Directory(path.join(configDir, 'provider_sessions')),
    secretRedactor: redactor,
    httpClient: _providerHttpClient,
    clock: _clock,
  );

  // Keep verified local sessions separate from legacy raw cookie imports.
  late final ProviderSession _localSessions = ProviderSession(
    cookiesDirectory: Directory(
      path.join(configDir, 'provider_local_sessions'),
    ),
    secretRedactor: redactor,
    httpClient: _providerHttpClient,
    clock: _clock,
  );

  final _pending =
      <(int, String), ({String token, ProviderLogin login, Timer timer})>{};
  final _active = <(int, String), Object>{};
  final _verifiedAt = <(int, String), DateTime>{};
  final _writes = <(int, String), Future<void>>{};

  // Local replacement and all downstream pushes must finish in the same order.
  Future<T> _serialize<T>(
    (int, String) key,
    Future<T> Function() operation,
  ) async {
    final previous = _writes[key];
    final done = Completer<void>();
    _writes[key] = done.future;
    try {
      if (previous != null) await previous;
      return await operation();
    } finally {
      if (identical(_writes[key], done.future)) {
        unawaited(_writes.remove(key));
      }
      done.complete();
    }
  }

  void _cancelLogin(int userId, String providerId) {
    _pending.remove((userId, providerId))?.timer.cancel();
  }

  Future<Map<String, Object?>> signIn(
    int userId,
    String providerId,
    Map<String, Object?> body, {
    required bool allowAdult,
  }) async {
    final key = (userId, providerId);
    if (_active.containsKey(key)) {
      throw const ConflictError('Sign-in already in progress.');
    }
    final attempt = Object();
    _active[key] = attempt;
    try {
      final descriptor = await sessions.manifest(providerId);
      if (descriptor['accountUnavailable'] case final String reason) {
        throw ServiceUnavailableError(reason);
      }
      if (!(descriptor['capabilities'] as List).contains('login')) {
        throw const ServiceUnavailableError('Sign-in is unavailable.');
      }
      if (!identical(_active[key], attempt)) {
        throw const ConflictError('This sign-in has been superseded.');
      }
      if (body.values.any((v) => v is! String)) {
        throw const ValidationError('Invalid sign-in fields.');
      }
      final ProviderLogin login;
      final Map<String, String> fields;
      if (body.containsKey('challenge')) {
        final pending = _pending[key];
        if (pending == null || pending.token != body['challenge']) {
          throw const ValidationError('Sign-in expired. Start again.');
        }
        _cancelLogin(userId, providerId);
        login = pending.login;
        fields = {'code': body['code'] as String? ?? ''};
      } else {
        _cancelLogin(userId, providerId);
        login = ProviderLogin(providerId, _providerHttpClient);
        fields = {
          'username': body['username'] as String? ?? '',
          'password': body['password'] as String? ?? '',
        };
      }
      if (fields.values.any((v) => v.trim().isEmpty || v.length > 2048)) {
        throw const ValidationError('Missing or invalid sign-in fields.');
      }
      final String? session;
      try {
        session = await login.submit(fields);
      } on DomainError catch (e) {
        if (descriptor['localSession'] == true) rethrow;
        if (e.code == 'provider_browser_required') rethrow;
        throw const ValidationError('Provider rejected sign-in. Start again.');
      } on Object {
        throw const ValidationError(
          'Could not verify sign-in. Check your credentials or code and start again.',
        );
      }
      if (!identical(_active[key], attempt)) {
        throw const ConflictError('This sign-in has been superseded.');
      }
      if (session == null) {
        final random = Random.secure();
        final token = base64UrlEncode(
          List.generate(24, (_) => random.nextInt(256)),
        );
        _pending[key] = (
          token: token,
          login: login,
          timer: Timer(const Duration(minutes: 5), () => _pending.remove(key)),
        );
        return {'challenge': token};
      }
      if (descriptor['localSession'] == true) {
        final Object? decoded;
        try {
          decoded = jsonDecode(session);
        } on FormatException {
          throw const ValidationError('Invalid provider session format.');
        }
        if (decoded is! List<Object?>) {
          throw const ValidationError('Invalid provider session format.');
        }
        final entries = decoded;
        final scope = descriptor['downloadDomain'] as String?;
        final cookies = parseScopedSession(
          entries,
          descriptor['cookieDomain']! as String,
          downloadDomain:
              entries.whereType<Map<String, Object?>>().any(
                (c) => c['domain'] == scope,
              )
              ? scope
              : null,
          clock: _clock,
        );
        if (cookies.isEmpty) {
          throw const ValidationError('Empty provider session.');
        }
        return await _serialize(key, () async {
          if (!identical(_active[key], attempt)) {
            throw const ConflictError('This sign-in has been superseded.');
          }
          final store = _localSessions.store(userId, providerId);
          store.registerWithRedactor(redactor, cookies);
          if (descriptor['sessionProtocol'] == 'verified-v1') {
            await _revokeVerified(userId, providerId);
          }
          if (!identical(_active[key], attempt)) {
            throw const ConflictError('This sign-in has been superseded.');
          }
          await store.save(cookies);
          _verifiedAt[key] = _clock();
          return getSessionStatus(userId, providerId, allowAdult: allowAdult);
        });
      }
      return await saveAndSyncSession(
        userId: userId,
        providerId: providerId,
        rawCookieInput: session,
        allowAdult: allowAdult,
      );
    } finally {
      if (identical(_active[key], attempt)) _active.remove(key);
    }
  }

  /// Returns non-secret provider session status for [userId], filtering target
  /// instances according to [allowAdult].
  Future<Map<String, Object?>> getSessionStatus(
    int userId,
    String providerId, {
    required bool allowAdult,
  }) async {
    final descriptor = await sessions.manifest(providerId);
    final local = descriptor['localSession'] == true;
    final store = (local ? _localSessions : sessions).store(userId, providerId);
    final cookies = await store.load();
    final saved =
        cookies.isNotEmpty ||
        (local && (await sessions.store(userId, providerId).load()).isNotEmpty);
    var connected =
        cookies.isNotEmpty && descriptor['accountUnavailable'] == null;
    String? verificationWarning;
    final scoped = local && descriptor['sessionProtocol'] == 'verified-v1';
    final key = (userId, providerId);
    final checked = _verifiedAt[key];
    if (scoped &&
        connected &&
        (checked == null ||
            _clock().difference(checked) >= const Duration(minutes: 5))) {
      try {
        await _verify(userId, providerId);
      } on DomainError catch (error) {
        if (error is UnauthorizedError || error is ForbiddenError) {
          connected = false;
        } else {
          verificationWarning =
              'Could not re-verify session with provider right now.';
        }
      }
    }
    DateTime? updatedAt;
    if (saved && await store.file.exists()) {
      updatedAt = (await store.file.stat()).modified.toUtc();
    }
    final allowedTargets = _enabledProviderTargets(allowAdult: allowAdult);
    final allowedIds = allowedTargets.map((instance) => instance.id).toSet();
    final cachedResults = _lastSyncResults[(userId, providerId)];
    final syncedInstances = cachedResults != null
        ? cachedResults
              .where((entry) => allowedIds.contains(entry['instanceId']))
              .toList(growable: false)
        : _buildDefaultSyncList(allowedTargets);
    final sync = VerifiedProviderSync(
      database,
      integrationService,
      userId,
      providerId,
      clock: _clock,
    );
    return <String, Object?>{
      'saved': saved,
      'connected': connected,
      if (connected) 'cookieHint': '${cookies.length} provider cookies stored',
      if (updatedAt != null) 'updatedAt': updatedAt.toIso8601String(),
      'verificationWarning': ?verificationWarning,
      if (scoped && descriptor['downloadDomain'] != null)
        'downloadGrant': cookies.any(
          (c) => c.domain == descriptor['downloadDomain'],
        ),
      if (scoped) 'revocationPending': _allTargets().any(sync.pending),
      'syncedInstances': scoped
          ? allowedTargets.map(sync.status).toList()
          : local
          ? []
          : syncedInstances,
    };
  }

  Future<void> _verify(int userId, String providerId) async {
    final key = (userId, providerId);
    _verifiedAt.remove(key);
    final result = await _localSessions.invoke(
      userId,
      providerId,
      'verifySession',
      {},
    );
    if (result['verified'] != true) {
      throw const ForbiddenError('Session rejected.');
    }
    _verifiedAt[key] = _clock();
  }

  Iterable<ServiceInstanceRecord> _allTargets() =>
      database.listInstances().where(
        (instance) =>
            instance.kind == ServiceInstanceKind.inkarr ||
            instance.kind == ServiceInstanceKind.phonarr,
      );

  Future<void> _revokeVerified(int userId, String providerId) async {
    final sync = VerifiedProviderSync(
      database,
      integrationService,
      userId,
      providerId,
      clock: _clock,
    );
    await Future.wait(_allTargets().map(sync.revoke));
  }

  Future<Map<String, Object?>> syncVerified(
    int userId,
    String providerId, {
    required bool allowAdult,
    String? downloadInstanceId,
    bool? allowDownloads,
  }) => _serialize((userId, providerId), () async {
    final descriptor = await sessions.manifest(providerId);
    if (descriptor['localSession'] != true ||
        descriptor['sessionProtocol'] != 'verified-v1') {
      throw const ServiceUnavailableError(
        'Verified session sync is unavailable.',
      );
    }
    final cookies = await _localSessions.store(userId, providerId).load();
    if (cookies.isEmpty) throw const ValidationError('Sign in before syncing.');
    await _verify(userId, providerId);
    final sync = VerifiedProviderSync(
      database,
      integrationService,
      userId,
      providerId,
      clock: _clock,
    );
    final targets = _enabledProviderTargets(allowAdult: allowAdult);
    final purchase = cookies
        .where((c) => c.domain == descriptor['cookieDomain'])
        .toList();
    final hasStorefrontGrant =
        descriptor['downloadProtocol'] == 'originals-v1' &&
        descriptor['downloadDomain'] != null &&
        cookies.any((c) => c.domain == descriptor['downloadDomain']);
    if (downloadInstanceId != null) {
      final target = targets
          .where((instance) => instance.id == downloadInstanceId)
          .firstOrNull;
      if (target == null) {
        throw const ForbiddenError(
          'Sign in again and select an eligible instance.',
        );
      }
      if (allowDownloads == false) {
        await sync.deliver(target, purchase);
      } else {
        if (!hasStorefrontGrant) {
          throw const ForbiddenError(
            'Sign in again and select an eligible instance.',
          );
        }
        await sync.deliver(target, cookies, originals: true);
      }
    } else {
      await Future.wait(
        targets.map((target) {
          final keepDownloads =
              hasStorefrontGrant && sync.status(target)['downloads'] == true;
          return keepDownloads
              ? sync.deliver(
                  target,
                  cookies,
                  originals: true,
                  rethrowBeforeSend: false,
                )
              : sync.deliver(target, purchase);
        }),
      );
    }
    return getSessionStatus(userId, providerId, allowAdult: allowAdult);
  });

  /// Parses, validates, persists (`0600`), and pushes [rawCookieInput] for
  /// [userId] to enabled Inkarr and Phonarr instances permitted by
  /// [allowAdult].
  Future<Map<String, Object?>> saveAndSyncSession({
    required int userId,
    required String providerId,
    required String rawCookieInput,
    required bool allowAdult,
  }) async {
    final key = (userId, providerId);
    _active.remove(key);
    _cancelLogin(userId, providerId);
    return _serialize(key, () async {
      final descriptor = await sessions.manifest(providerId);
      if (descriptor['accountUnavailable'] case final String reason) {
        throw ServiceUnavailableError(reason);
      }
      if (descriptor['localSession'] == true) {
        throw const ServiceUnavailableError('Sign in to verify this account.');
      }
      await sessions.save(userId, providerId, rawCookieInput);
      final cookies = await sessions.store(userId, providerId).load();

      final sessionPayload = <String, Object?>{
        'cookies': cookies.map((cookie) => cookie.toJson()).toList(),
        'updatedAt': _clock().toUtc().toIso8601String(),
      };

      final syncResults = await Future.wait(
        _enabledProviderTargets(allowAdult: allowAdult).map((instance) async {
          final client = integrationService.createFulfillmentClient(instance);
          try {
            await client.syncProviderSession(
              providerId: providerId,
              userId: userId,
              sessionPayload: sessionPayload,
            );
            return <String, Object?>{
              'instanceId': instance.id,
              'instanceName': instance.name,
              'kind': instance.kind.wireValue,
              'synced': true,
              'syncedAt': _clock().toUtc().toIso8601String(),
            };
          } on Object catch (error) {
            return <String, Object?>{
              'instanceId': instance.id,
              'instanceName': instance.name,
              'kind': instance.kind.wireValue,
              'synced': false,
              'message': redactor.redactString(error.toString()),
            };
          } finally {
            client.close();
          }
        }),
      );

      _lastSyncResults[(userId, providerId)] =
          List<Map<String, Object?>>.unmodifiable(syncResults);
      return <String, Object?>{
        'saved': true,
        'connected': true,
        'cookieHint': '${cookies.length} provider cookies stored',
        'updatedAt': _clock().toUtc().toIso8601String(),
        'syncedInstances': syncResults,
      };
    });
  }

  /// Removes [userId]'s persisted provider cookies and revokes them from all
  /// enabled Inkarr and Phonarr instances.
  Future<List<Map<String, Object?>>> clearAndRevokeSession(
    int userId,
    String providerId,
  ) async {
    final store = sessions.store(userId, providerId);
    final key = (userId, providerId);
    _active.remove(key);
    _cancelLogin(userId, providerId);
    return _serialize(key, () async {
      _verifiedAt.remove(key);
      final legacy = (await store.load()).isNotEmpty;
      await _localSessions.store(userId, providerId).clear();
      await store.clear();
      await _revokeVerified(userId, providerId);
      if (!legacy &&
          (await ProviderExtension.stores())[providerId]?['localSession'] ==
              true) {
        return <Map<String, Object?>>[];
      }

      final results = await Future.wait(
        _enabledProviderTargets().map((instance) async {
          final client = integrationService.createFulfillmentClient(instance);
          try {
            await client.clearProviderSession(
              providerId: providerId,
              userId: userId,
            );
            return <String, Object?>{
              'instanceId': instance.id,
              'instanceName': instance.name,
              'kind': instance.kind.wireValue,
              'synced': true,
              'syncedAt': _clock().toUtc().toIso8601String(),
              'message': 'Session revoked',
            };
          } on Object catch (error) {
            return <String, Object?>{
              'instanceId': instance.id,
              'instanceName': instance.name,
              'kind': instance.kind.wireValue,
              'synced': false,
              'message': redactor.redactString(error.toString()),
            };
          } finally {
            client.close();
          }
        }),
      );

      _lastSyncResults.remove((userId, providerId));
      return results;
    });
  }

  /// Lists purchased works from the user's purchased library, filtering
  /// adult works strictly through [AdultPolicy].
  Future<List<Map<String, Object?>>> listPurchasedWorks({
    required int userId,
    required String providerId,
    required bool serverAllowAdult,
    required bool userAllowAdult,
    String? query,
  }) async {
    final descriptor = await sessions.manifest(providerId);
    if (descriptor['accountUnavailable'] case final String reason) {
      throw ServiceUnavailableError(reason);
    }
    final access = descriptor['localSession'] == true
        ? _localSessions
        : sessions;
    final store = access.store(userId, providerId);
    final cookies = await store.load();
    if (cookies.isEmpty) {
      throw const NotFoundError(
        'No provider session cookies are configured for this account.',
      );
    }
    store.registerWithRedactor(redactor, cookies);

    final List<Map<String, Object?>> works;
    try {
      works = await access.items(userId, providerId, 'purchases', query: query);
    } on DomainError {
      _verifiedAt.remove((userId, providerId));
      rethrow;
    }

    final results = <Map<String, Object?>>[];
    for (final work in works) {
      final mediaType = MediaType.tryParse(work['mediaType'] as String?);
      if (mediaType == null) continue;
      final cover = work['coverUrl'] as String?;
      final canonicalId = CanonicalMediaId(
        mediaType: mediaType,
        providerId: providerId,
        externalId: work['externalId']! as String,
      );
      final isAdult =
          work['isAdult'] != false ||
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
      final coverUrl = cover != null && cover.trim().isNotEmpty
          ? coverStore.registerCover(
              mediaId: canonicalId,
              isAdult: isAdult,
              remoteUrl: cover,
            )
          : null;
      results.add(<String, Object?>{
        'workId': work['externalId']! as String,
        'title': work['title'],
        if (work['circle'] != null) 'circle': work['circle'],
        'mediaType': mediaType.wireValue,
        'coverUrl': ?coverUrl,
        'isAdult': isAdult,
        if (work['purchasedAt'] != null) 'purchasedAt': work['purchasedAt'],
        'availabilityStatus': availability,
      });
    }
    return results;
  }

  void close() {
    for (final pending in _pending.values) {
      pending.timer.cancel();
    }
    _pending.clear();
    _active.clear();
    if (_ownsHttpClient) {
      _providerHttpClient.close();
    }
  }

  List<ServiceInstanceRecord> _enabledProviderTargets({bool? allowAdult}) {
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
}
