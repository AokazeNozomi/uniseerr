import 'package:path/path.dart' as path;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';
import 'package:uniseerr/src/config/uniseerr_config.dart';
import 'package:uniseerr/src/domain/adult_policy.dart';
import 'package:uniseerr/src/domain/media_identity.dart';
import 'package:uniseerr/src/services/portal_serializers.dart';
import 'package:uniseerr/src/services/request_service.dart';
import 'package:uniseerr/src/storage/blocklist_repository.dart';
import 'package:uniseerr/src/storage/issue_repository.dart';
import 'package:uniseerr/src/storage/uniseerr_database.dart';
import 'package:uniseerr/src/storage/uniseerr_models.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';

void main() {
  group('Domain models and policies', () {
    test('CanonicalMediaId produces collision-free keys across providers and types', () {
      final movieTmdb = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '100',
      );
      final tvTmdb = CanonicalMediaId(
        mediaType: MediaType.tv,
        providerId: 'tmdb',
        externalId: '100',
      );
      final animeAnilist = CanonicalMediaId(
        mediaType: MediaType.anime,
        providerId: 'anilist',
        externalId: '100',
      );
      final mangaAnilist = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'anilist',
        externalId: '100',
      );
      final audioRetail = CanonicalMediaId(
        mediaType: MediaType.audio,
        providerId: 'retail',
        externalId: 'RJ01000001',
      );

      final keys = <String>{
        movieTmdb.key,
        tvTmdb.key,
        animeAnilist.key,
        mangaAnilist.key,
        audioRetail.key,
      };
      expect(keys, hasLength(5));
      expect(movieTmdb.key, 'movie:tmdb:100');
      expect(audioRetail.key, 'audio:retail:RJ01000001');
      expect(CanonicalMediaId.fromJson(movieTmdb.toJson()), equals(movieTmdb));
      expect(CanonicalMediaId.tryParse(movieTmdb.key), equals(movieTmdb));
      expect(
        CanonicalMediaId.tryParse('manga:custom:ns:item:42'),
        equals(
          CanonicalMediaId(
            mediaType: MediaType.manga,
            providerId: 'custom',
            externalId: 'ns:item:42',
          ),
        ),
      );
      expect(CanonicalMediaId.tryParse('invalid:tmdb:100'), isNull);
      expect(CanonicalMediaId.tryParse('movie::100'), isNull);
      expect(CanonicalMediaId.tryParse('movie:tmdb:'), isNull);
      expect(CanonicalMediaId.tryParse(':tmdb:100'), isNull);
    });

    test('CatalogItem and CatalogDetail round-trip through JSON', () {
      final detail = CatalogDetail(
        id: CanonicalMediaId(
          mediaType: MediaType.anime,
          providerId: 'anilist',
          externalId: '21',
        ),
        title: 'Example Series',
        subtitle: 'Original Title',
        overview: 'An overview.',
        creators: const <String>['Studio One'],
        tags: const <String>['Adventure'],
        language: 'ja',
        contentRating: ContentRating.safe,
        isAdult: false,
        coverRef: 'https://s4.anilist.co/cover.jpg',
        canonicalUrl: 'https://anilist.co/anime/21',
        releaseDate: '2024-01-10',
        metrics: const <String, Object?>{'averageScore': 88},
        previewRefs: const <String>['https://example.com/preview1.jpg'],
        unitCount: 12,
        status: 'RELEASING',
        runtimeMinutes: 24,
        externalIds: const <String, Object?>{'anilistId': 21, 'malId': 42},
      );

      final decodedDetail = CatalogDetail.fromJson(detail.toJson());
      expect(decodedDetail.id, equals(detail.id));
      expect(decodedDetail.unitCount, 12);
      expect(decodedDetail.externalIds['malId'], 42);

      final summary = decodedDetail.toSummary().copyWith(
        libraryStatus: 'available',
      );
      final decodedSummary = CatalogItem.fromJson(summary.toJson());
      expect(decodedSummary.libraryStatus, 'available');
      expect(decodedSummary.creators, const <String>['Studio One']);
    });

    test('AdultPolicy enforces AND semantics, cache scopes, and rating classification', () {
      expect(
        AdultPolicy.effectiveAllowAdult(
          serverAllowAdult: false,
          userAllowAdult: false,
        ),
        isFalse,
      );
      expect(
        AdultPolicy.effectiveAllowAdult(
          serverAllowAdult: true,
          userAllowAdult: false,
        ),
        isFalse,
      );
      expect(
        AdultPolicy.effectiveAllowAdult(
          serverAllowAdult: false,
          userAllowAdult: true,
        ),
        isFalse,
      );
      expect(
        AdultPolicy.effectiveAllowAdult(
          serverAllowAdult: true,
          userAllowAdult: true,
        ),
        isTrue,
      );

      expect(
        AdultPolicy.canView(
          isAdult: false,
          serverAllowAdult: false,
          userAllowAdult: false,
        ),
        isTrue,
      );
      expect(
        AdultPolicy.canView(
          isAdult: true,
          serverAllowAdult: true,
          userAllowAdult: false,
        ),
        isFalse,
      );
      expect(
        AdultPolicy.canView(
          isAdult: true,
          serverAllowAdult: true,
          userAllowAdult: true,
        ),
        isTrue,
      );

      expect(
        AdultPolicy.cacheScope(serverAllowAdult: true, userAllowAdult: false),
        'sfw',
      );
      expect(
        AdultPolicy.cacheScope(serverAllowAdult: true, userAllowAdult: true),
        'adult',
      );

      for (final rating in const <String>[
        'adult',
        'NSFW',
        'r18',
        'R-18',
        '18+',
        'Rx',
        'erotica',
        'Explicit',
      ]) {
        expect(AdultPolicy.isAdultRating(rating), isTrue, reason: rating);
      }
      for (final rating in const <String?>[
        null,
        '',
        'safe',
        'PG-13',
        'general',
      ]) {
        expect(AdultPolicy.isAdultRating(rating), isFalse, reason: '$rating');
      }
    });

    test('CanonicalMediaId trims and lowercases providerId', () {
      final normalized = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: '  AniList  ',
        externalId: '42',
      );
      expect(normalized.providerId, 'anilist');
      expect(normalized.key, 'manga:anilist:42');
    });
  });

  group('UniseerrConfig', () {
    test('uses safe SFW /config-only defaults and redacts secrets', () {
      final config = UniseerrConfig.fromEnvironment(<String, String>{});
      expect(config.port, 8080);
      expect(config.bindHost, '0.0.0.0');
      expect(config.configDir, '/config');
      expect(config.authMode, AuthMode.local);
      expect(config.allowAdultContent, isFalse);
      expect(config.anilistEnabled, isTrue);
      expect(config.oidcProviderName, 'OIDC');
      expect(config.oidcScopes, 'openid profile email');
      expect(config.oidcAutoLogin, isFalse);
      expect(config.oidcAllowLocalFallback, isFalse);
      expect(config.externalAdminUsers, isEmpty);
      expect(config.externalAdminGroups, isEmpty);
      expect(config.jpProxyUri, isNull);
      expect(config.databasePath, path.join('/config', 'UniSeerr.db'));
      final summary = config.toRedactedSummary();
      expect(summary['externalAdminUsersConfigured'], isFalse);
      expect(summary['externalAdminUserCount'], 0);
      expect(summary['externalAdminGroupsConfigured'], isFalse);
      expect(summary['externalAdminGroupCount'], 0);
      expect(summary['jpProxyConfigured'], isFalse);
    });

    test(
      'parses overrides, registers secrets, and never exposes secret values',
      () {
        final config = UniseerrConfig.fromEnvironment(<String, String>{
          'PORT': '9090',
          'AUTH_MODE': 'oidc',
          'PUBLIC_BASE_URL': 'https://requests.example.com/',
          'TRUSTED_PROXIES': '10.0.0.0/8, 172.16.0.1',
          'ALLOW_ADULT_CONTENT': 'true',
          'TMDB_API_KEY': 'tmdb-secret-value-1234',
          'ANILIST_ENABLED': 'false',
          'OIDC_ISSUER_URL': 'https://auth.example.com',
          'OIDC_CLIENT_ID': 'uniseerr-client',
          'OIDC_CLIENT_SECRET': 'oidc-secret-value-5678',
          'OIDC_ALLOWED_GROUPS': 'media, admins',
          'OIDC_ADMIN_GROUPS': 'admins',
          'OIDC_ADULT_GROUPS': 'adult-users',
          'OIDC_AUTO_LOGIN': '1',
          'OIDC_ALLOW_LOCAL_FALLBACK': 'yes',
          'EXTERNAL_ADMIN_USERS': ' Alice, BOB , ',
          'EXTERNAL_ADMIN_GROUPS': ' Admins, Media-Admins ',
          'JP_PROXY_URL':
              'http://proxyuser:p%40ssword123@jp-proxy.internal:8888',
        });

        expect(config.port, 9090);
        expect(config.authMode, AuthMode.oidc);
        expect(config.publicBaseUrl, 'https://requests.example.com');
        expect(config.allowAdultContent, isTrue);
        expect(config.anilistEnabled, isFalse);
        expect(config.oidcConfigured, isTrue);
        expect(config.oidcAutoLogin, isTrue);
        expect(config.oidcAllowLocalFallback, isTrue);
        expect(config.oidcAllowedGroups, <String>{'media', 'admins'});
        expect(config.externalAdminUsers, <String>{'alice', 'bob'});
        expect(config.externalAdminGroups, <String>{'admins', 'media-admins'});
        expect(config.jpProxyUri?.host, 'jp-proxy.internal');
        expect(config.jpProxyUri?.port, 8888);

        final directConfig = UniseerrConfig(
          externalAdminUsers: const <String>{' CharLie '},
          externalAdminGroups: const <String>{' Ops '},
        );
        expect(directConfig.externalAdminUsers, <String>{'charlie'});
        expect(directConfig.externalAdminGroups, <String>{'ops'});

        final redactor = SecretRedactor();
        config.registerSecrets(redactor);
        expect(
          redactor.redactString(
            'leak tmdb-secret-value-1234 oidc-secret-value-5678 p%40ssword123 p@ssword123',
          ),
          'leak [REDACTED] [REDACTED] [REDACTED] [REDACTED]',
        );

        final summary = config.toRedactedSummary();
        expect(summary['tmdbApiKeyConfigured'], isTrue);
        expect(summary['oidcClientSecretConfigured'], isTrue);
        expect(summary['externalAdminUsersConfigured'], isTrue);
        expect(summary['externalAdminUserCount'], 2);
        expect(summary['externalAdminGroupsConfigured'], isTrue);
        expect(summary['externalAdminGroupCount'], 2);
        expect(summary['jpProxyConfigured'], isTrue);
        expect(summary.toString(), isNot(contains('tmdb-secret-value-1234')));
        expect(summary.toString(), isNot(contains('oidc-secret-value-5678')));
        expect(summary.toString(), isNot(contains('jp-proxy.internal')));
        expect(summary.toString(), isNot(contains('p%40ssword123')));
        expect(summary.toString(), isNot(contains('p@ssword123')));
      },
    );

    test('fails closed on invalid environment values', () {
      expect(
        () => UniseerrConfig.fromEnvironment(<String, String>{'PORT': '0'}),
        throwsFormatException,
      );
      expect(
        () => UniseerrConfig.fromEnvironment(<String, String>{
          'AUTH_MODE': 'magic',
        }),
        throwsFormatException,
      );
      expect(
        () => UniseerrConfig.fromEnvironment(<String, String>{
          'ALLOW_ADULT_CONTENT': 'maybe',
        }),
        throwsFormatException,
      );
      expect(
        () => UniseerrConfig.fromEnvironment(<String, String>{
          'OIDC_ALLOW_LOCAL_FALLBACK': 'sometimes',
        }),
        throwsFormatException,
      );
      expect(
        () => UniseerrConfig.fromEnvironment(<String, String>{
          'PUBLIC_BASE_URL': 'javascript:alert(1)',
        }),
        throwsFormatException,
      );
      for (final badProxy in const <String>[
        'socks5://proxy.example.com:1080',
        'ftp://proxy.example.com:21',
        'http:///missing-host',
        'http://proxy.example.com:0',
        'http://proxy.example.com:70000',
        'http://proxy.example.com:8888\r\ninjected',
        'not a url',
      ]) {
        expect(
          () => UniseerrConfig.fromEnvironment(<String, String>{
            'JP_PROXY_URL': badProxy,
          }),
          throwsFormatException,
          reason: 'Expected FormatException for JP_PROXY_URL="$badProxy"',
        );
      }
    });
  });

  group('UniseerrDatabase', () {
    late UniseerrDatabase database;

    setUp(() {
      database = UniseerrDatabase.inMemory();
    });

    tearDown(() {
      database.close();
    });

    test('opens WAL database file cleanly inside config directory', () {
      final tempDir = createPackageTestTempDir('uniseerr-db-test-');
      final dbPath = path.join(tempDir.path, 'UniSeerr.db');
      final fileDatabase = UniseerrDatabase.open(dbPath);
      try {
        final modeRow = fileDatabase.manager.database.select(
          'PRAGMA journal_mode;',
        );
        expect(modeRow.first.values.first.toString().toLowerCase(), 'wal');
        expect(fileDatabase.manager.schemaVersion, 5);
      } finally {
        fileDatabase.close();
      }
    });

    test('enforces atomic initial admin guard and user uniqueness', () {
      final admin = database.users.createInitialAdmin(
        username: 'Admin',
        displayName: 'Administrator',
        passwordHash: 'argon2id-hash',
      );
      expect(admin.role, UserRole.admin);
      expect(admin.toJson().containsKey('passwordHash'), isFalse);

      expect(
        () => database.users.createInitialAdmin(
          username: 'second',
          displayName: 'Second Admin',
        ),
        throwsA(isA<ConflictError>()),
      );

      expect(
        () => database.users.createUser(
          username: 'admin',
          displayName: 'Duplicate Case',
        ),
        throwsA(isA<ConflictError>()),
      );

      // Multiple local users with NULL OIDC issuer/subject are permitted.
      database.users.createUser(username: 'alice', displayName: 'Alice');
      database.users.createUser(
        username: 'bob',
        displayName: 'Bob',
        oidcIssuer: 'https://auth.example.com',
        oidcSubject: 'sub-1',
      );
      expect(
        () => database.users.createUser(
          username: 'charlie',
          displayName: 'Charlie',
          oidcIssuer: 'https://auth.example.com',
          oidcSubject: 'sub-1',
        ),
        throwsA(isA<ConflictError>()),
      );
    });

    test('enforces origin-change secret guard and redacts secrets in ServiceInstanceRecord.toJson()', () {
      final instance = database.instances.createInstance(
        id: 'inkarr-1',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr',
        baseUrl: 'http://inkarr.internal:8081',
        apiKey: 'secret-api-key',
        webhookSecret: 'secret-webhook-key',
        mediaTypes: const <MediaType>[MediaType.manga],
      );

      final json = instance.toJson();
      expect(json['apiKeySet'], isTrue);
      expect(json['webhookSecretSet'], isTrue);
      expect(json.containsKey('apiKeyConfigured'), isFalse);
      expect(json.containsKey('webhookSecretConfigured'), isFalse);
      expect(json.containsKey('apiKey'), isFalse);
      expect(json.containsKey('webhookSecret'), isFalse);
      expect(json.toString(), isNot(contains('secret-api-key')));
      expect(json.toString(), isNot(contains('secret-webhook-key')));

      // Same origin (trailing slash normalized) allows renaming without re-supplying secrets.
      final renamed = database.instances.updateInstance(
        'inkarr-1',
        name: 'Inkarr Main',
        baseUrl: 'http://inkarr.internal:8081/',
      );
      expect(renamed.name, 'Inkarr Main');
      expect(renamed.apiKey, 'secret-api-key');

      // Different origin without secrets rejected.
      expect(
        () => database.instances.updateInstance(
          'inkarr-1',
          baseUrl: 'http://other.internal:8081',
        ),
        throwsA(isA<ValidationError>()),
      );
      // Supplying only apiKey while webhookSecret exists rejected.
      expect(
        () => database.instances.updateInstance(
          'inkarr-1',
          baseUrl: 'http://other.internal:8081',
          apiKey: 'new-key',
        ),
        throwsA(isA<ValidationError>()),
      );
      // Supplying only webhookSecret while apiKey exists rejected.
      expect(
        () => database.instances.updateInstance(
          'inkarr-1',
          baseUrl: 'http://other.internal:8081',
          webhookSecret: 'new-webhook',
        ),
        throwsA(isA<ValidationError>()),
      );
      // Explicit replacement succeeds.
      final moved = database.instances.updateInstance(
        'inkarr-1',
        baseUrl: 'http://other.internal:8081',
        apiKey: 'new-key',
        webhookSecret: 'new-webhook',
      );
      expect(moved.apiKey, 'new-key');
      expect(moved.webhookSecret, 'new-webhook');

      // Explicit clearing also satisfies the guard.
      final cleared = database.instances.updateInstance(
        'inkarr-1',
        baseUrl: 'http://third.internal:8081',
        clearApiKey: true,
        clearWebhookSecret: true,
      );
      expect(cleared.apiKey, isNull);
      expect(cleared.webhookSecret, isNull);
      expect(cleared.toJson()['apiKeySet'], isFalse);
      expect(cleared.toJson()['webhookSecretSet'], isFalse);
      expect(cleared.toJson().containsKey('apiKeyConfigured'), isFalse);
      expect(cleared.toJson().containsKey('webhookSecretConfigured'), isFalse);
    });

    test('caps oidc_auth_states at 1000 rows and consumes atomically', () {
      final baseTime = DateTime.utc(2026, 1, 1, 12);

      // Insert 1 expired row first; it must be pruned immediately on next insert.
      database.auth.insertOidcAuthState(
        stateHash: 'expired-state',
        nonce: 'n-exp',
        codeVerifier: 'v-exp',
        browserBindingHash: 'b-exp',
        redirectPath: '/',
        expiresAt: baseTime.subtract(const Duration(seconds: 5)),
        now: baseTime.subtract(const Duration(minutes: 10)),
      );

      for (var index = 0; index < 1005; index++) {
        final timestamp = baseTime.add(Duration(milliseconds: index));
        database.auth.insertOidcAuthState(
          stateHash: 'state-$index',
          nonce: 'nonce-$index',
          codeVerifier: 'verifier-$index',
          browserBindingHash: 'binding-$index',
          redirectPath: '/discover',
          expiresAt: timestamp.add(const Duration(minutes: 10)),
          now: timestamp,
        );
      }

      expect(database.auth.countOidcAuthStates(), 1000);
      expect(
        database.auth.consumeOidcAuthState('expired-state', now: baseTime),
        isNull,
      );
      expect(
        database.auth.consumeOidcAuthState('state-0', now: baseTime),
        isNull,
      );
      expect(
        database.auth.consumeOidcAuthState('state-4', now: baseTime),
        isNull,
      );

      final consumed = database.auth.consumeOidcAuthState(
        'state-1004',
        now: baseTime.add(const Duration(minutes: 1)),
      );
      expect(consumed, isNotNull);
      expect(consumed!.nonce, 'nonce-1004');

      // Replay must return null.
      expect(
        database.auth.consumeOidcAuthState(
          'state-1004',
          now: baseTime.add(const Duration(minutes: 1)),
        ),
        isNull,
      );
    });

    test(
      'stores collision-free library items and tracks rolling request quotas',
      () {
        final movieId = CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '50',
        );
        final animeId = CanonicalMediaId(
          mediaType: MediaType.anime,
          providerId: 'anilist',
          externalId: '50',
        );
        database
          ..library.upsertLibraryItem(
            id: movieId,
            title: 'SFW Movie',
            isAdult: false,
          )
          ..library.upsertLibraryItem(
            id: animeId,
            title: 'Adult Anime',
            isAdult: true,
          );
        expect(
          database.library.listLibraryItems(allowAdult: false),
          hasLength(1),
        );
        expect(
          database.library.listLibraryItems(allowAdult: true),
          hasLength(2),
        );

        final userA = database.users.createUser(
          username: 'usera',
          displayName: 'User A',
          allowAdult: true,
        );

        // Quota tracking window works accurately.
        final now = DateTime.utc(2026, 2, 1);
        final req = database.requests.createMediaRequest(
          mediaId: movieId,
          title: 'SFW Movie',
          isAdult: false,
          requestedByUserId: userA.id,
          now: now,
        );
        database.requests.recordQuotaEvent(
          userId: userA.id,
          mediaType: MediaType.movie,
          requestId: req.id,
          now: now,
        );
        expect(
          database.requests.countQuotaEventsSince(
            userA.id,
            now.subtract(const Duration(days: 7)),
          ),
          1,
        );
        expect(
          database.requests.countQuotaEventsSince(
            userA.id,
            now.add(const Duration(seconds: 1)),
          ),
          0,
        );
      },
    );

    test(
      'supports active/adult media request queries and adult ratcheting',
      () {
        final movieId = CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '777',
        );
        final createdAt = DateTime.utc(2026, 3, 1, 10);
        final sfwRequest = database.requests.createMediaRequest(
          mediaId: movieId,
          title: 'Initial Request',
          isAdult: false,
          status: RequestStatus.pending,
          now: createdAt,
        );
        database.requests.createMediaRequest(
          mediaId: movieId,
          title: 'Cancelled Request',
          isAdult: false,
          status: RequestStatus.cancelled,
          now: createdAt.add(const Duration(minutes: 1)),
        );
        database.requests.createMediaRequest(
          mediaId: movieId,
          title: 'Denied Request',
          isAdult: false,
          status: RequestStatus.denied,
          now: createdAt.add(const Duration(minutes: 2)),
        );

        expect(
          database.requests
              .findActiveRequestForMedia(movieId, allowAdult: false)
              ?.id,
          sfwRequest.id,
        );
        expect(database.requests.hasAdultRequestForMedia(movieId), isFalse);

        final ratchetTime = createdAt.add(const Duration(minutes: 5));
        database.requests.ratchetRequestAdult(sfwRequest.id, now: ratchetTime);
        final ratcheted = database.requests.getMediaRequestById(sfwRequest.id)!;
        expect(ratcheted.isAdult, isTrue);
        expect(ratcheted.updatedAt, ratchetTime);

        expect(
          database.requests.findActiveRequestForMedia(
            movieId,
            allowAdult: false,
          ),
          isNull,
        );
        expect(
          database.requests
              .findActiveRequestForMedia(movieId, allowAdult: true)
              ?.id,
          sfwRequest.id,
        );
        expect(database.requests.hasAdultRequestForMedia(movieId), isTrue);

        // A cancelled adult request still causes hasAdultRequestForMedia to return true.
        final cancelledAdultId = CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'retail',
          externalId: 'RJ999',
        );
        database.requests.createMediaRequest(
          mediaId: cancelledAdultId,
          title: 'Cancelled Adult',
          isAdult: true,
          status: RequestStatus.cancelled,
          now: createdAt,
        );
        expect(
          database.requests.hasAdultRequestForMedia(cancelledAdultId),
          isTrue,
        );
        expect(
          database.requests.findActiveRequestForMedia(
            cancelledAdultId,
            allowAdult: true,
          ),
          isNull,
        );
      },
    );

    test(
      'findActiveRequestForMedia excludes failed and available requests',
      () {
        final mediaId = CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '888001',
        );
        final now = DateTime.utc(2026, 12, 29, 10, 0);
        database.requests.createMediaRequest(
          mediaId: mediaId,
          title: 'Failed Movie',
          isAdult: false,
          status: RequestStatus.failed,
          now: now,
        );
        expect(
          database.requests.findActiveRequestForMedia(
            mediaId,
            allowAdult: true,
          ),
          isNull,
        );
        database.requests.createMediaRequest(
          mediaId: mediaId,
          title: 'Available Movie',
          isAdult: false,
          status: RequestStatus.available,
          now: now.add(const Duration(minutes: 1)),
        );
        expect(
          database.requests.findActiveRequestForMedia(
            mediaId,
            allowAdult: true,
          ),
          isNull,
        );
        final active = database.requests.createMediaRequest(
          mediaId: mediaId,
          title: 'Processing Movie',
          isAdult: false,
          status: RequestStatus.processing,
          now: now.add(const Duration(minutes: 2)),
        );
        expect(
          database.requests
              .findActiveRequestForMedia(mediaId, allowAdult: true)
              ?.id,
          active.id,
        );
      },
    );

    test('ratchetInstanceAdultData marks associated library items and requests adult', () {
      final createdAt = DateTime.utc(2026, 12, 23, 12, 0);
      final ratchetAt = createdAt.add(const Duration(minutes: 30));
      database
        ..instances.createInstance(
          id: 'inkarr-target',
          kind: ServiceInstanceKind.inkarr,
          name: 'Target Inkarr',
          baseUrl: 'http://inkarr-target:8080',
          isAdult: false,
          now: createdAt,
        )
        ..instances.createInstance(
          id: 'inkarr-other',
          kind: ServiceInstanceKind.inkarr,
          name: 'Other Inkarr',
          baseUrl: 'http://inkarr-other:8080',
          isAdult: false,
          now: createdAt,
        );

      final targetLibraryId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'retail',
        externalId: 'RJ100001',
      );
      final otherLibraryId = CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: 'retail',
        externalId: 'RJ100002',
      );
      database
        ..library.upsertLibraryItem(
          id: targetLibraryId,
          title: 'Target Item',
          isAdult: false,
          instanceId: 'inkarr-target',
          updatedAt: createdAt,
        )
        ..library.upsertLibraryItem(
          id: otherLibraryId,
          title: 'Other Item',
          isAdult: false,
          instanceId: 'inkarr-other',
          updatedAt: createdAt,
        );

      final targetRequest = database.requests.createMediaRequest(
        mediaId: targetLibraryId,
        title: 'Target Request',
        isAdult: false,
        fulfillmentInstanceId: 'inkarr-target',
        now: createdAt,
      );
      final otherRequest = database.requests.createMediaRequest(
        mediaId: otherLibraryId,
        title: 'Other Request',
        isAdult: false,
        fulfillmentInstanceId: 'inkarr-other',
        now: createdAt,
      );

      final unassignedPending = database.requests.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'retail',
          externalId: 'RJ100099',
        ),
        title: 'Unassigned Pending Target Request',
        isAdult: false,
        status: RequestStatus.pending,
        options: const <String, Object?>{'targetInstanceId': 'inkarr-target'},
        now: createdAt,
      );
      final otherAssignedWithStaleOption = database.requests.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'retail',
          externalId: 'RJ100098',
        ),
        title: 'Assigned Elsewhere',
        isAdult: false,
        status: RequestStatus.submitted,
        fulfillmentInstanceId: 'inkarr-other',
        options: const <String, Object?>{'targetInstanceId': 'inkarr-target'},
        now: createdAt,
      );

      final issueRepo = IssueRepository(database.manager);
      final blocklistRepo = BlocklistRepository(database.manager);
      final createdBy = database.users.createUser(
        username: 'reporter',
        displayName: 'Reporter',
        now: createdAt,
      );
      final targetIssue = issueRepo
          .createIssueWithComment(
            mediaId: targetLibraryId,
            title: 'Target Issue',
            isAdult: false,
            issueType: IssueType.other,
            createdByUserId: createdBy.id,
            message: 'Issue body',
            now: createdAt,
          )
          .issue;
      final pendingTargetIssue = issueRepo
          .createIssueWithComment(
            mediaId: unassignedPending.mediaId,
            title: 'Pending Target Issue',
            isAdult: false,
            issueType: IssueType.other,
            createdByUserId: createdBy.id,
            message: 'Issue body 2',
            now: createdAt,
          )
          .issue;
      final otherIssue = issueRepo
          .createIssueWithComment(
            mediaId: otherLibraryId,
            title: 'Other Issue',
            isAdult: false,
            issueType: IssueType.other,
            createdByUserId: createdBy.id,
            message: 'Other body',
            now: createdAt,
          )
          .issue;
      blocklistRepo.upsertItem(
        mediaId: targetLibraryId,
        title: 'Target Blocked',
        isAdult: false,
        now: createdAt,
      );
      blocklistRepo.upsertItem(
        mediaId: unassignedPending.mediaId,
        title: 'Pending Target Blocked',
        isAdult: false,
        now: createdAt,
      );
      blocklistRepo.upsertItem(
        mediaId: otherLibraryId,
        title: 'Other Blocked',
        isAdult: false,
        now: createdAt,
      );

      database.requests.ratchetInstanceAdultData(
        'inkarr-target',
        now: ratchetAt,
      );

      final ratchetedItem = database.library.getLibraryItem(targetLibraryId)!;
      expect(ratchetedItem.isAdult, isTrue);
      expect(ratchetedItem.updatedAt, ratchetAt);
      expect(database.library.getLibraryItem(otherLibraryId)!.isAdult, isFalse);

      final ratchetedReq = database.requests.getMediaRequestById(
        targetRequest.id,
      )!;
      expect(ratchetedReq.isAdult, isTrue);
      expect(ratchetedReq.updatedAt, ratchetAt);
      expect(
        database.requests.getMediaRequestById(otherRequest.id)!.isAdult,
        isFalse,
      );
      expect(
        database.requests.getMediaRequestById(unassignedPending.id)!.isAdult,
        isTrue,
      );
      expect(
        database.requests
            .getMediaRequestById(otherAssignedWithStaleOption.id)!
            .isAdult,
        isFalse,
      );
      expect(issueRepo.getIssueById(targetIssue.id)!.isAdult, isTrue);
      expect(issueRepo.getIssueById(pendingTargetIssue.id)!.isAdult, isTrue);
      expect(issueRepo.getIssueById(otherIssue.id)!.isAdult, isFalse);
      expect(blocklistRepo.getItem(targetLibraryId)!.isAdult, isTrue);
      expect(blocklistRepo.getItem(unassignedPending.mediaId)!.isAdult, isTrue);
      expect(blocklistRepo.getItem(otherLibraryId)!.isAdult, isFalse);
    });

    test('upsertLibraryItem ratchets isAdult monotonically on conflict', () {
      final mediaId = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '888',
      );
      database.library.upsertLibraryItem(
        id: mediaId,
        title: 'Adult Movie',
        isAdult: true,
      );
      expect(database.library.getLibraryItem(mediaId)!.isAdult, isTrue);

      database.library.upsertLibraryItem(
        id: mediaId,
        title: 'Updated Title From SFW Sync',
        isAdult: false,
      );
      final afterUpsert = database.library.getLibraryItem(mediaId)!;
      expect(afterUpsert.title, 'Updated Title From SFW Sync');
      expect(afterUpsert.isAdult, isTrue);
    });

    test('createMediaRequestWithQuota and approvePendingMediaRequest enforce atomic state transitions', () {
      final now = DateTime.utc(2026, 12, 1);
      final user = database.users.createUser(
        username: 'quota-user',
        displayName: 'Quota User',
        role: UserRole.user,
        quotaLimit: 1,
        now: now,
      );
      final firstId = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '9001',
      );
      final secondId = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '9002',
      );

      final created = database.requests.createMediaRequestWithQuota(
        mediaId: firstId,
        title: 'First Movie',
        isAdult: false,
        allowAdult: false,
        requestedByUserId: user.id,
        enforceQuota: true,
        quotaLimit: 1,
        quotaWindowStartUtc: now.subtract(const Duration(days: 7)),
        now: now,
      );
      expect(created.status, RequestStatus.pending);
      expect(
        () => database.requests.createMediaRequestWithQuota(
          mediaId: secondId,
          title: 'Second Movie',
          isAdult: false,
          allowAdult: false,
          requestedByUserId: user.id,
          enforceQuota: true,
          quotaLimit: 1,
          quotaWindowStartUtc: now.subtract(const Duration(days: 7)),
          now: now,
        ),
        throwsA(isA<RateLimitError>()),
      );

      final approved = database.requests.approvePendingMediaRequest(
        created.id,
        now: now,
      );
      expect(approved.status, RequestStatus.approved);
      expect(
        () =>
            database.requests.approvePendingMediaRequest(created.id, now: now),
        throwsA(isA<ConflictError>()),
      );

      expect(
        RequestService.acceptsFulfillmentUpdate(
          approved,
          RequestStatus.pending,
          0,
        ),
        isFalse,
      );
      final submitted = database.requests.updateMediaRequest(
        created.id,
        status: RequestStatus.submitted,
        progressPercent: 20,
        now: now,
      );
      expect(
        RequestService.acceptsFulfillmentUpdate(
          submitted,
          RequestStatus.approved,
          100,
        ),
        isFalse,
      );

      expect(PortalSerializers.readEnabledDomains(database), MediaType.values);
      database.settings.set('enabledDomains', '');
      expect(PortalSerializers.readEnabledDomains(database), isEmpty);
    });

    test('uses fixed-width UTC timestamps and idx_sessions_expires_at for session expiry cleanup', () {
      final zeroMicro = DateTime.utc(2026, 5, 1, 12, 0, 0);
      final withMicro = DateTime.utc(2026, 5, 1, 12, 0, 0, 0, 500);
      final user = database.users.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
        now: zeroMicro,
      );

      database.auth.createSession(
        tokenHash: 'expired',
        userId: user.id,
        expiresAt: zeroMicro,
        now: zeroMicro,
      );
      database.auth.createSession(
        tokenHash: 'active',
        userId: user.id,
        expiresAt: withMicro,
        now: zeroMicro,
      );

      final plan = database.manager.database.select(
        'EXPLAIN QUERY PLAN DELETE FROM sessions WHERE expires_at <= ?;',
        <Object?>[formatSqliteUtcTimestamp(zeroMicro)],
      );
      final details = plan.map((row) => '${row['detail']}').join(' ');
      expect(details, contains('idx_sessions_expires_at'));

      final deleted = database.auth.deleteExpiredSessions(now: zeroMicro);
      expect(deleted, 1);
      expect(database.auth.getSession('expired', now: zeroMicro), isNull);
      expect(database.auth.getSession('active', now: zeroMicro), isNotNull);

      database.library.upsertLibraryItem(
        id: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '1',
        ),
        title: 'Zero Micro',
        isAdult: false,
        updatedAt: zeroMicro,
      );
      database.library.upsertLibraryItem(
        id: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '2',
        ),
        title: 'With Micro',
        isAdult: false,
        updatedAt: withMicro,
      );
      final ordered = database.library.listLibraryItems(allowAdult: false);
      expect(ordered.map((item) => item.externalId).toList(), <String>[
        '2',
        '1',
      ]);
    });

    test('transitionIfAccepted atomically blocks available -> failed', () {
      final user = database.users.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
      );
      final created = database.requests.createMediaRequest(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '42',
        ),
        title: 'Completed Film',
        isAdult: false,
        requestedByUserId: user.id,
        status: RequestStatus.available,
        progressPercent: 100,
      );
      final rejected = database.requests.transitionIfAccepted(
        created.id,
        predicate: (current) => RequestService.acceptsFulfillmentUpdate(
          current,
          RequestStatus.failed,
          0,
        ),
        status: RequestStatus.failed,
        stage: 'failed',
        error: 'should not overwrite terminal available',
      );
      expect(rejected, isNull);
      final persisted = database.requests.getMediaRequestById(created.id)!;
      expect(persisted.status, RequestStatus.available);
      expect(persisted.error, isNull);
    });

    test('migrates v1 24-char UTC timestamps to 27-char microsecond width across all tables', () {
      final tempDir = createPackageTestTempDir('uniseerr-v2-migration-');
      final dbPath = path.join(tempDir.path, 'UniSeerr.db');
      const legacyTs = '2026-05-01T12:00:00.123Z';
      const expectedTs = '2026-05-01T12:00:00.123000Z';
      const alreadyNormalizedTs = '2026-05-01T12:00:00.456789Z';

      // Bootstrap schema once, then rewind schema_migrations to v1 and seed
      // legacy 24-char millisecond timestamps into every table's columns.
      final initialDb = UniseerrDatabase.open(dbPath);
      initialDb.close();

      final raw = sqlite3.open(dbPath);
      try {
        raw
          ..execute('DELETE FROM schema_migrations WHERE version >= 2;')
          ..execute('DROP TABLE IF EXISTS media_issue_comments;')
          ..execute('DROP TABLE IF EXISTS media_issues;')
          ..execute('DROP TABLE IF EXISTS blocklist_items;')
          ..execute('DROP TABLE IF EXISTS override_rules;')
          ..execute('DROP TABLE IF EXISTS metadata_builtin_tombstones;')
          ..execute('DROP TABLE IF EXISTS metadata_extensions;')
          ..execute('DROP TABLE IF EXISTS metadata_repo_entries;')
          ..execute('DROP TABLE IF EXISTS metadata_extension_repos;')
          ..execute('DROP TABLE IF EXISTS watch_rule_matches;')
          ..execute('DROP TABLE watch_rules;')
          ..execute('''
              CREATE TABLE watch_rules (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                name TEXT NOT NULL,
                media_type TEXT NOT NULL,
                provider_id TEXT NOT NULL,
                query TEXT NOT NULL,
                max_pages INTEGER NOT NULL DEFAULT 3,
                is_adult INTEGER NOT NULL DEFAULT 0 CHECK (is_adult IN (0, 1)),
                enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
                auto_paused INTEGER NOT NULL DEFAULT 0 CHECK (auto_paused IN (0, 1)),
                last_checked_at TEXT,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
              );
              ''')
          ..execute(
            'CREATE INDEX idx_watch_rules_user ON watch_rules(user_id);',
          )
          ..execute(
            'CREATE INDEX idx_watch_rules_enabled_adult ON watch_rules(enabled, is_adult);',
          )
          ..execute('''
              INSERT INTO users (
                id, username, display_name, role, created_at, updated_at
              ) VALUES (1, 'legacy', 'Legacy', 'admin', '$legacyTs', '$alreadyNormalizedTs');
              ''')
          ..execute('''
              INSERT INTO sessions (token_hash, user_id, expires_at, created_at)
              VALUES ('legacy-expired', 1, '$legacyTs', '$legacyTs');
              ''')
          ..execute('''
              INSERT INTO sessions (token_hash, user_id, expires_at, created_at)
              VALUES ('legacy-active', 1, '$alreadyNormalizedTs', '$legacyTs');
              ''')
          ..execute('''
              INSERT INTO api_keys (
                id, user_id, name, key_prefix, key_hash, last_used_at, created_at
              ) VALUES
                (1, 1, 'used', 'us_1', 'hash-1', '$legacyTs', '$legacyTs'),
                (2, 1, 'unused', 'us_2', 'hash-2', NULL, '$legacyTs');
              ''')
          ..execute('''
              INSERT INTO oidc_auth_states (
                state_hash, nonce, code_verifier, browser_binding_hash,
                redirect_path, expires_at, created_at
              ) VALUES ('s1', 'n1', 'v1', 'b1', '/', '$legacyTs', '$legacyTs');
              ''')
          ..execute('''
              INSERT INTO app_settings (key, value, updated_at)
              VALUES ('k1', 'v1', '$legacyTs');
              ''')
          ..execute('''
              INSERT INTO service_instances (
                id, kind, name, base_url, media_types_json, extra_json,
                created_at, updated_at
              ) VALUES ('inst-1', 'radarr', 'Radarr', 'http://radarr:7878', '[]', '{}', '$legacyTs', '$legacyTs');
              ''')
          ..execute('''
              INSERT INTO library_items (
                media_type, provider_id, external_id, canonical_ids_json,
                title, capabilities_state_json, updated_at
              ) VALUES ('movie', 'tmdb', '1', '{}', 'Film', '{}', '$legacyTs');
              ''')
          ..execute('''
              INSERT INTO media_requests (
                id, media_type, provider_id, external_id, title, status,
                options_json, created_at, updated_at
              ) VALUES (1, 'movie', 'tmdb', '1', 'Film', 'pending', '{}', '$legacyTs', '$legacyTs');
              ''')
          ..execute('''
              INSERT INTO quota_usage_events (id, user_id, media_type, request_id, created_at)
              VALUES (1, 1, 'movie', 1, '$legacyTs');
              ''')
          ..execute('''
              INSERT INTO watch_rules (
                id, user_id, name, media_type, provider_id, query,
                last_checked_at, created_at, updated_at
              ) VALUES
                (1, 1, 'checked', 'manga', 'anilist', 'q1', '$legacyTs', '$legacyTs', '$legacyTs'),
                (2, 1, 'unchecked', 'manga', 'anilist', 'q2', NULL, '$legacyTs', '$legacyTs');
              ''');
      } finally {
        raw.dispose();
      }

      final migrated = UniseerrDatabase.open(dbPath);
      try {
        expect(migrated.manager.schemaVersion, 5);
        final sql = migrated.manager.database;

        final userRow = sql
            .select('SELECT created_at, updated_at FROM users WHERE id = 1;')
            .single;
        expect(userRow['created_at'], expectedTs);
        expect(userRow['updated_at'], alreadyNormalizedTs);

        final sessionRow = sql
            .select(
              "SELECT expires_at, created_at FROM sessions WHERE token_hash = 'legacy-expired';",
            )
            .single;
        expect(sessionRow['expires_at'], expectedTs);
        expect(sessionRow['created_at'], expectedTs);

        final usedKeyRow = sql
            .select(
              'SELECT last_used_at, created_at FROM api_keys WHERE id = 1;',
            )
            .single;
        expect(usedKeyRow['last_used_at'], expectedTs);
        expect(usedKeyRow['created_at'], expectedTs);

        final unusedKeyRow = sql
            .select(
              'SELECT last_used_at, created_at FROM api_keys WHERE id = 2;',
            )
            .single;
        expect(unusedKeyRow['last_used_at'], isNull);
        expect(unusedKeyRow['created_at'], expectedTs);

        final oidcRow = sql
            .select(
              "SELECT expires_at, created_at FROM oidc_auth_states WHERE state_hash = 's1';",
            )
            .single;
        expect(oidcRow['expires_at'], expectedTs);
        expect(oidcRow['created_at'], expectedTs);

        final settingRow = sql
            .select("SELECT updated_at FROM app_settings WHERE key = 'k1';")
            .single;
        expect(settingRow['updated_at'], expectedTs);

        final instanceRow = sql
            .select(
              "SELECT created_at, updated_at FROM service_instances WHERE id = 'inst-1';",
            )
            .single;
        expect(instanceRow['created_at'], expectedTs);
        expect(instanceRow['updated_at'], expectedTs);

        final libraryRow = sql
            .select(
              "SELECT updated_at FROM library_items WHERE external_id = '1';",
            )
            .single;
        expect(libraryRow['updated_at'], expectedTs);

        final requestRow = sql
            .select(
              'SELECT created_at, updated_at FROM media_requests WHERE id = 1;',
            )
            .single;
        expect(requestRow['created_at'], expectedTs);
        expect(requestRow['updated_at'], expectedTs);

        final quotaRow = sql
            .select('SELECT created_at FROM quota_usage_events WHERE id = 1;')
            .single;
        expect(quotaRow['created_at'], expectedTs);

        final checkedRule = sql
            .select(
              'SELECT last_checked_at, created_at, updated_at FROM watch_rules WHERE id = 1;',
            )
            .single;
        expect(checkedRule['last_checked_at'], expectedTs);
        expect(checkedRule['created_at'], expectedTs);
        expect(checkedRule['updated_at'], expectedTs);

        final uncheckedRule = sql
            .select(
              'SELECT last_checked_at, created_at, updated_at FROM watch_rules WHERE id = 2;',
            )
            .single;
        expect(uncheckedRule['last_checked_at'], isNull);
        expect(uncheckedRule['created_at'], expectedTs);
        expect(uncheckedRule['updated_at'], expectedTs);

        // deleteExpiredSessions must cleanly purge the migrated expired row
        // while preserving the active row with a later microsecond timestamp.
        final cutoff = DateTime.utc(2026, 5, 1, 12, 0, 0, 123);
        expect(migrated.auth.deleteExpiredSessions(now: cutoff), 1);
        expect(migrated.auth.getSession('legacy-expired', now: cutoff), isNull);
        expect(
          migrated.auth.getSession('legacy-active', now: cutoff),
          isNotNull,
        );
      } finally {
        migrated.close();
      }
    });

    test('throttles api_key last_used_at updates and preserves library deep links on conflict', () {
      final baseTime = DateTime.utc(2026, 6, 1, 12);
      final user = database.users.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
        now: baseTime,
      );
      final key = database.auth.createApiKey(
        userId: user.id,
        name: 'key-1',
        keyPrefix: 'us_1234567',
        keyHash: sha256Hex('us_1234567_raw'),
        now: baseTime,
      );
      database.auth.touchApiKeyLastUsed(key.id, now: baseTime);
      expect(database.auth.getApiKeyByHash(key.keyHash)!.lastUsedAt, baseTime);
      database.auth.touchApiKeyLastUsed(
        key.id,
        now: baseTime.add(const Duration(seconds: 30)),
      );
      expect(database.auth.getApiKeyByHash(key.keyHash)!.lastUsedAt, baseTime);
      final later = baseTime.add(const Duration(seconds: 60));
      database.auth.touchApiKeyLastUsed(key.id, now: later);
      expect(database.auth.getApiKeyByHash(key.keyHash)!.lastUsedAt, later);

      database
        ..instances.createInstance(
          id: 'jellyfin-1',
          kind: ServiceInstanceKind.jellyfin,
          name: 'Jellyfin',
          baseUrl: 'http://jellyfin:8096',
          now: baseTime,
        )
        ..instances.createInstance(
          id: 'radarr-1',
          kind: ServiceInstanceKind.radarr,
          name: 'Radarr',
          baseUrl: 'http://radarr:7878',
          now: baseTime,
        );
      final mediaId = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '321',
      );
      database.library.upsertLibraryItem(
        id: mediaId,
        title: 'Example Film',
        isAdult: false,
        instanceId: 'jellyfin-1',
        playbackUrl: 'https://watch.example.com/item/321',
        coverRef: '/api/v1/covers/token/abc',
        capabilitiesState: const <String, Object?>{'lrcMode': 'en'},
        updatedAt: baseTime,
      );
      database.library.upsertLibraryItem(
        id: mediaId,
        title: 'Example Film Updated',
        isAdult: false,
        instanceId: 'radarr-1',
        playbackUrl: null,
        coverRef: null,
        capabilitiesState: const <String, Object?>{},
        updatedAt: later,
      );
      final merged = database.library.getLibraryItem(mediaId)!;
      expect(merged.title, 'Example Film Updated');
      expect(merged.instanceId, 'jellyfin-1');
      expect(merged.playbackUrl, 'https://watch.example.com/item/321');
      expect(merged.coverRef, '/api/v1/covers/token/abc');
      expect(merged.capabilitiesState['lrcMode'], 'en');

      // Same-instance update clears playbackUrl, coverRef, and capabilitiesState.
      database.library.upsertLibraryItem(
        id: mediaId,
        title: 'Example Film Cleared',
        isAdult: false,
        instanceId: 'jellyfin-1',
        playbackUrl: null,
        coverRef: null,
        capabilitiesState: const <String, Object?>{},
        updatedAt: later.add(const Duration(seconds: 1)),
      );
      final cleared = database.library.getLibraryItem(mediaId)!;
      expect(cleared.instanceId, 'jellyfin-1');
      expect(cleared.playbackUrl, isNull);
      expect(cleared.coverRef, isNull);
      expect(cleared.capabilitiesState, isEmpty);

      // Migrating between instances without playback/capabilities updates instanceId.
      database.instances.createInstance(
        id: 'radarr-2',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr 2',
        baseUrl: 'http://radarr-2:7878',
        now: baseTime,
      );
      final migratedId = CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '654',
      );
      database.library.upsertLibraryItem(
        id: migratedId,
        title: 'Migrating Film',
        isAdult: false,
        instanceId: 'radarr-1',
        updatedAt: baseTime,
      );
      database.library.upsertLibraryItem(
        id: migratedId,
        title: 'Migrating Film',
        isAdult: false,
        instanceId: 'radarr-2',
        updatedAt: later,
      );
      expect(
        database.library.getLibraryItem(migratedId)!.instanceId,
        'radarr-2',
      );

      expect(
        () => database.users.updateUser(user.id, email: '   '),
        throwsA(isA<ValidationError>()),
      );
      final req = database.requests.createMediaRequest(
        mediaId: mediaId,
        title: 'Example Film',
        isAdult: false,
        now: baseTime,
      );
      expect(
        () => database.requests.updateMediaRequest(req.id, message: '   '),
        throwsA(isA<ValidationError>()),
      );
    });

    test('migrates v2 database through v3+ preserving historical watch_rules schema and rows', () {
      final tempDir = createPackageTestTempDir('uniseerr_v3_mig_');
      final dbPath = path.join(tempDir.path, 'UniSeerr.db');
      final opener = UniseerrDatabase.open(dbPath);
      final u = opener.users.createInitialAdmin(
        username: 'mig-admin',
        displayName: 'Mig Admin',
      );
      opener.manager.database.execute(
        '''
        INSERT INTO watch_rules (
          user_id, name, media_type, provider_id, query, max_pages,
          is_adult, auto_request, enabled, auto_paused, created_at, updated_at
        ) VALUES (?, 'Legacy Rule', 'movie', 'tmdb', 'legacy', 3, 0, 0, 1, 0,
                  '2026-01-01T00:00:00.000000Z', '2026-01-01T00:00:00.000000Z');
        ''',
        <Object?>[u.id],
      );
      opener.close();
      final rawV2 = sqlite3.open(dbPath);
      try {
        rawV2
          ..execute('DROP TABLE IF EXISTS media_issue_comments;')
          ..execute('DROP TABLE IF EXISTS media_issues;')
          ..execute('DROP TABLE IF EXISTS blocklist_items;')
          ..execute('DROP TABLE IF EXISTS override_rules;')
          ..execute('DROP TABLE IF EXISTS metadata_builtin_tombstones;')
          ..execute('DROP TABLE IF EXISTS metadata_extensions;')
          ..execute('DROP TABLE IF EXISTS metadata_repo_entries;')
          ..execute('DROP TABLE IF EXISTS metadata_extension_repos;')
          ..execute('DROP TABLE IF EXISTS watch_rule_matches;')
          ..execute(
            'CREATE TABLE watch_rules_v2 AS SELECT id, user_id, name, media_type, provider_id, query, max_pages, is_adult, enabled, auto_paused, last_checked_at, created_at, updated_at FROM watch_rules;',
          )
          ..execute('DROP TABLE watch_rules;')
          ..execute('''
            CREATE TABLE watch_rules (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
              name TEXT NOT NULL,
              media_type TEXT NOT NULL,
              provider_id TEXT NOT NULL,
              query TEXT NOT NULL,
              max_pages INTEGER NOT NULL DEFAULT 3,
              is_adult INTEGER NOT NULL DEFAULT 0 CHECK (is_adult IN (0, 1)),
              enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
              auto_paused INTEGER NOT NULL DEFAULT 0 CHECK (auto_paused IN (0, 1)),
              last_checked_at TEXT,
              created_at TEXT NOT NULL,
              updated_at TEXT NOT NULL
            );
          ''')
          ..execute('INSERT INTO watch_rules SELECT * FROM watch_rules_v2;')
          ..execute('DROP TABLE watch_rules_v2;')
          ..execute('DELETE FROM schema_migrations WHERE version >= 3;');
      } finally {
        rawV2.dispose();
      }

      final upgraded = UniseerrDatabase.open(dbPath);
      addTearDown(upgraded.close);
      final rows = upgraded.manager.database.select(
        'SELECT name, auto_request FROM watch_rules;',
      );
      expect(rows, hasLength(1));
      expect(rows.single['name'], 'Legacy Rule');
      expect(rows.single['auto_request'], 0);
      final matchTables = upgraded.manager.database.select(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'watch_rule_matches';",
      );
      expect(matchTables, hasLength(1));
    });

    test('upgrades v4 database to v5 adding use_proxy, 4 new tables, and 5 indexes', () {
      final tempDir = createPackageTestTempDir('uniseerr-v5-migration-');
      final dbPath = path.join(tempDir.path, 'UniSeerr.db');
      final initial = UniseerrDatabase.open(dbPath);
      initial.close();

      // Rewind schema to v4 by removing v5 objects and rebuilding metadata_extensions without use_proxy.
      final rawV4 = sqlite3.open(dbPath);
      try {
        rawV4
          ..execute('DROP TABLE IF EXISTS media_issue_comments;')
          ..execute('DROP TABLE IF EXISTS media_issues;')
          ..execute('DROP TABLE IF EXISTS blocklist_items;')
          ..execute('DROP TABLE IF EXISTS override_rules;')
          ..execute('DROP TABLE IF EXISTS metadata_extensions;')
          ..execute('''
            CREATE TABLE metadata_extensions (
              id TEXT PRIMARY KEY,
              name TEXT NOT NULL,
              version TEXT NOT NULL,
              description TEXT NOT NULL DEFAULT '',
              manifest_json TEXT NOT NULL,
              source_repo_id TEXT REFERENCES metadata_extension_repos(id) ON DELETE SET NULL,
              source_url TEXT,
              script_path TEXT,
              expected_sha256 TEXT NOT NULL,
              approved_sha256 TEXT,
              trusted_at TEXT,
              is_builtin INTEGER NOT NULL DEFAULT 0 CHECK (is_builtin IN (0, 1)),
              enabled INTEGER NOT NULL DEFAULT 0 CHECK (enabled IN (0, 1)),
              show_in_discover INTEGER NOT NULL DEFAULT 0 CHECK (show_in_discover IN (0, 1)),
              settings_json TEXT NOT NULL DEFAULT '{}',
              content_rating TEXT NOT NULL CHECK (content_rating IN ('safe', 'mixed', 'adult')),
              languages_json TEXT NOT NULL,
              media_json TEXT NOT NULL,
              hosts_json TEXT NOT NULL,
              covers_json TEXT NOT NULL,
              last_error TEXT,
              installed_at TEXT NOT NULL,
              updated_at TEXT NOT NULL
            );
          ''')
          ..execute('''
            CREATE INDEX idx_metadata_extensions_enabled_discover
              ON metadata_extensions(enabled, show_in_discover);
          ''')
          ..execute('''
            INSERT INTO metadata_extensions (
              id, name, version, description, manifest_json, expected_sha256,
              content_rating, languages_json, media_json, hosts_json,
              covers_json, installed_at, updated_at
            ) VALUES (
              'legacy-ext', 'Legacy Ext', '1.0.0', '', '{}', '${'a' * 64}',
              'safe', '[]', '[]', '[]', '[]',
              '2026-01-01T00:00:00.000000Z', '2026-01-01T00:00:00.000000Z'
            );
          ''')
          ..execute('DELETE FROM schema_migrations WHERE version >= 5;');
      } finally {
        rawV4.dispose();
      }

      final upgraded = UniseerrDatabase.open(dbPath);
      addTearDown(upgraded.close);
      expect(upgraded.manager.schemaVersion, 5);
      final sql = upgraded.manager.database;

      final tables = sql
          .select(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('override_rules', 'blocklist_items', 'media_issues', 'media_issue_comments');",
          )
          .map((row) => row['name'] as String)
          .toSet();
      expect(tables, <String>{
        'override_rules',
        'blocklist_items',
        'media_issues',
        'media_issue_comments',
      });

      final indexes = sql
          .select(
            "SELECT name FROM sqlite_master WHERE type = 'index' AND name IN ('idx_override_rules_priority', 'idx_blocklist_adult_created', 'idx_media_issues_status_adult_updated', 'idx_media_issues_identity', 'idx_media_issue_comments_issue_created');",
          )
          .map((row) => row['name'] as String)
          .toSet();
      expect(indexes, <String>{
        'idx_override_rules_priority',
        'idx_blocklist_adult_created',
        'idx_media_issues_status_adult_updated',
        'idx_media_issues_identity',
        'idx_media_issue_comments_issue_created',
      });

      // Legacy row survives with use_proxy = NULL, accepts 0 and 1, rejects 2.
      final legacy = upgraded.metadataExtensions.getInstalledById(
        'legacy-ext',
      )!;
      expect(legacy.useProxy, isNull);
      sql.execute(
        "UPDATE metadata_extensions SET use_proxy = 1 WHERE id = 'legacy-ext';",
      );
      expect(
        upgraded.metadataExtensions.getInstalledById('legacy-ext')!.useProxy,
        isTrue,
      );
      sql.execute(
        "UPDATE metadata_extensions SET use_proxy = 0 WHERE id = 'legacy-ext';",
      );
      expect(
        upgraded.metadataExtensions.getInstalledById('legacy-ext')!.useProxy,
        isFalse,
      );
      expect(
        () => sql.execute(
          "UPDATE metadata_extensions SET use_proxy = 2 WHERE id = 'legacy-ext';",
        ),
        throwsA(isA<SqliteException>()),
      );
    });

    test('UniseerrConfig parses scheduler interval env vars and rejects invalid values', () {
      final defaults = UniseerrConfig.fromEnvironment(const <String, String>{});
      expect(defaults.librarySyncIntervalMinutes, 15);
      expect(defaults.requestPollIntervalSeconds, 60);

      final disabled = UniseerrConfig.fromEnvironment(const <String, String>{
        'LIBRARY_SYNC_INTERVAL_MINUTES': '0',
        'REQUEST_POLL_INTERVAL_SECONDS': '0',
      });
      expect(disabled.librarySyncIntervalMinutes, 0);
      expect(disabled.requestPollIntervalSeconds, 0);

      for (final (key, badValue) in const <(String, String)>[
        ('LIBRARY_SYNC_INTERVAL_MINUTES', '-1'),
        ('REQUEST_POLL_INTERVAL_SECONDS', 'abc'),
      ]) {
        expect(
          () => UniseerrConfig.fromEnvironment(<String, String>{key: badValue}),
          throwsA(isA<FormatException>()),
          reason: 'Expected FormatException for $key=$badValue',
        );
      }
    });
  });
}
