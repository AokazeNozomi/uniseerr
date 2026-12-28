import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:uniseerr/uniseerr.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = createPackageTestTempDir('uniseerr_scheduler_test_');
  });

  test('PortalScheduler guards overlapping ticks, disables zero intervals, and awaits in-flight ticks on stop', () async {
    final firstSyncStarted = Completer<void>();
    final releaseFirstSync = Completer<void>();
    var syncCalls = 0;

    final database = UniseerrDatabase.inMemory()
      ..createInstance(
        id: 'jellyfin-1',
        kind: ServiceInstanceKind.jellyfin,
        name: 'Jellyfin',
        baseUrl: 'http://jellyfin:8096',
        apiKey: 'jf-key',
      );
    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        anilistEnabled: false,
        librarySyncIntervalMinutes: 0,
        requestPollIntervalSeconds: 0,
        watchRuleIntervalMinutes: 0,
      ),
      database: database,
      internalHttpClient: MockClient((request) async {
        syncCalls += 1;
        if (!firstSyncStarted.isCompleted) {
          firstSyncStarted.complete();
        }
        await releaseFirstSync.future;
        return http.Response('{"Items":[]}', 200);
      }),
    );
    addTearDown(app.close);

    // Zero intervals do not schedule timers and stop cleanly.
    app.portalScheduler.start();
    await app.portalScheduler.stop();

    final scheduler = PortalScheduler(
      librarySyncService: app.librarySyncService,
      requestService: app.requestService,
      watchRuleService: app.watchRuleService,
      librarySyncInterval: Duration.zero,
      requestPollInterval: Duration.zero,
      watchRuleInterval: Duration.zero,
      redactor: app.redactor,
    );
    scheduler.start();

    final firstTick = scheduler.runLibrarySyncTick();
    await firstSyncStarted.future;
    // Concurrent tick while first is in flight must skip immediately without overlapping.
    await scheduler.runLibrarySyncTick();
    expect(syncCalls, 1);

    var stopFinished = false;
    final stopFuture = scheduler.stop().then((_) {
      stopFinished = true;
    });
    expect(stopFinished, isFalse);

    releaseFirstSync.complete();
    await firstTick;
    await stopFuture;
    expect(stopFinished, isTrue);
  });

  test('WatchRuleService.runScheduledRules enforces Option A baseline guard, deduped notifications, autoRequest, quota, and adult revocation', () async {
    final now = DateTime.utc(2026, 12, 27, 20, 0);
    final notifications = <({String url, Map<String, Object?> payload})>[];
    var providerCalls = 0;
    var currentSearchResults = <Map<String, Object?>>[
      <String, Object?>{
        'id': 101,
        'media_type': 'movie',
        'title': 'Existing Movie',
        'release_date': '2026-01-01',
        'adult': false,
      },
    ];

    final database = UniseerrDatabase.inMemory()
      ..setSetting('allowAdultContent', 'true')
      ..setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw')
      ..setSetting('adultWebhookUrl', 'https://hooks.example.com/adult')
      ..createInstance(
        id: 'radarr-sfw',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr SFW',
        baseUrl: 'http://radarr-sfw:7878',
        apiKey: 'radarr-key',
        mediaTypes: const <MediaType>[MediaType.movie],
        defaultRootFolder: '/movies',
        defaultQualityProfileId: 1,
      );

    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        allowAdultContent: true,
        tmdbApiKey: 'tmdb-key',
        anilistEnabled: false,
      ),
      database: database,
      clock: () => now,
      tmdbClient: TmdbClient(
        apiKey: 'tmdb-key',
        httpClient: MockClient((request) async {
          providerCalls += 1;
          return http.Response(
            jsonEncode(<String, Object?>{
              'page': 1,
              'results': currentSearchResults,
            }),
            200,
          );
        }),
      ),
      internalHttpClient: MockClient((request) async {
        if (request.url.host == 'radarr-sfw' &&
            request.url.path == '/api/v3/movie' &&
            request.method == 'POST') {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          return http.Response(
            jsonEncode(<String, Object?>{
              'id': 900,
              'title': body['title'],
              'tmdbId': body['tmdbId'],
              'monitored': true,
              'hasFile': false,
            }),
            201,
          );
        }
        return http.Response('[]', 200);
      }),
      notificationHttpClient: MockClient((request) async {
        notifications.add((
          url: request.url.toString(),
          payload: jsonDecode(request.body) as Map<String, Object?>,
        ));
        return http.Response('{"ok":true}', 200);
      }),
    );
    addTearDown(app.close);

    final notifyOwner = database.createInitialAdmin(
      username: 'notify-admin',
      displayName: 'Notify Admin',
      allowAdult: true,
      now: now,
    );
    final autoOwner = database.createUser(
      username: 'auto-member',
      displayName: 'Auto Member',
      role: UserRole.user,
      allowAdult: false,
      autoApprove: false,
      quotaLimit: 1,
      now: now,
    );
    final inactiveOwner = database.createUser(
      username: 'inactive',
      displayName: 'Inactive',
      role: UserRole.user,
      isActive: false,
      now: now,
    );
    final revokedAdultOwner = database.createUser(
      username: 'revoked',
      displayName: 'Revoked',
      role: UserRole.user,
      allowAdult: true,
      now: now,
    );

    // Seed one notify-only rule, one autoRequest rule (quota=1, autoApprove=false),
    // one inactive-owner rule, and one adult rule whose owner loses adult access.
    final notifyRule = database.createWatchRule(
      userId: notifyOwner.id,
      name: 'Notify Movies',
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      query: 'sci-fi',
      maxPages: 1,
      autoRequest: false,
      now: now,
    );
    final autoRule = database.createWatchRule(
      userId: autoOwner.id,
      name: 'Auto Movies',
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      query: 'sci-fi',
      maxPages: 1,
      autoRequest: true,
      now: now,
    );
    database.createWatchRule(
      userId: inactiveOwner.id,
      name: 'Inactive Rule',
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      query: 'inactive',
      maxPages: 1,
      now: now,
    );
    final adultRule = database.createWatchRule(
      userId: revokedAdultOwner.id,
      name: 'Revoked Adult Rule',
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      query: 'adult-only',
      maxPages: 1,
      isAdult: true,
      now: now,
    );
    // Revoke adult access without using AdminService so scheduler itself must catch & auto-pause.
    database.updateUser(revokedAdultOwner.id, allowAdult: false, now: now);

    // Pre-mark 102 as owned so autoRequest skips owned items.
    database.upsertLibraryItem(
      id: CanonicalMediaId(
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        externalId: '102',
      ),
      title: 'Already Owned',
      isAdult: false,
      instanceId: 'radarr-sfw',
      updatedAt: now,
    );

    // Run 1: baseline run seeds matches with ZERO notifications and ZERO requests.
    // DiscoverService caches the identical (providerId, query, page) lookup across both rules.
    await app.watchRuleService.runScheduledRules();
    expect(providerCalls, 1);
    expect(notifications, isEmpty);
    expect(database.listMediaRequests(allowAdult: true), isEmpty);
    expect(database.getWatchRuleById(notifyRule.id)!.lastCheckedAt, isNotNull);
    expect(database.getWatchRuleById(autoRule.id)!.lastCheckedAt, isNotNull);
    expect(database.getWatchRuleById(adultRule.id)!.autoPaused, isTrue);
    expect(database.getWatchRuleById(adultRule.id)!.enabled, isFalse);

    // Simulate 60-minute watch tick after DiscoverService's 5-minute TTL cache expires.
    app.discoverService.invalidateCache();

    // Run 2: introduce 102 (already owned), 103 (new #1), and 104 (new #2, hits quota=1).
    currentSearchResults = <Map<String, Object?>>[
      <String, Object?>{
        'id': 101,
        'media_type': 'movie',
        'title': 'Existing Movie',
        'release_date': '2026-01-01',
        'adult': false,
      },
      <String, Object?>{
        'id': 102,
        'media_type': 'movie',
        'title': 'Already Owned',
        'release_date': '2026-01-02',
        'adult': false,
      },
      <String, Object?>{
        'id': 103,
        'media_type': 'movie',
        'title': 'New Release One',
        'release_date': '2026-01-03',
        'adult': false,
      },
      <String, Object?>{
        'id': 104,
        'media_type': 'movie',
        'title': 'New Release Two',
        'release_date': '2026-01-04',
        'adult': false,
      },
    ];
    final run2 = await app.watchRuleService.runScheduledRules();

    // notifyRule sent ONE SFW webhook for the new matches.
    final watchRuleNotifs = notifications
        .where((n) => n.payload['event'] == 'watch_rule_matches')
        .toList();
    expect(watchRuleNotifs, hasLength(1));
    expect(watchRuleNotifs.single.url, 'https://hooks.example.com/sfw');

    // autoRule skipped owned 102, created pending request for 103, and stopped on quota=1 before 104.
    expect(run2['errors'], 0);
    expect(run2['requestsSubmitted'], 1);
    final requests = database.listMediaRequests(allowAdult: true);
    expect(requests, hasLength(1));
    expect(requests.single.externalId, '103');
    expect(requests.single.status, RequestStatus.pending);
    expect(requests.single.requestedByUserId, autoOwner.id);

    // Run 3: identical results while quota=1 emit zero duplicate notifications or requests.
    notifications.clear();
    await app.watchRuleService.runScheduledRules();
    expect(notifications, isEmpty);
    expect(database.listMediaRequests(allowAdult: true), hasLength(1));

    // Run 4: once quota increases to 2, match 104 (left unseen after RateLimitError) is submitted.
    database.updateUser(autoOwner.id, quotaLimit: 2, now: now);
    final run4 = await app.watchRuleService.runScheduledRules();
    expect(run4['requestsSubmitted'], 1);
    final allRequests = database.listMediaRequests(allowAdult: true);
    expect(
      allRequests.map((r) => r.externalId).toSet(),
      equals(<String>{'103', '104'}),
    );
  });

  test('WatchRuleService.runScheduledRules re-reads owner and server adult policy after async search', () async {
    final now = DateTime.utc(2026, 12, 27, 20, 0);
    final notifications = <Map<String, Object?>>[];
    var revokeDuringSearch = false;
    final database = UniseerrDatabase.inMemory()
      ..setSetting('allowAdultContent', 'true')
      ..setSetting('adultWebhookUrl', 'https://hooks.example.com/adult');

    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        allowAdultContent: true,
        tmdbApiKey: 'tmdb-key',
        anilistEnabled: false,
      ),
      database: database,
      clock: () => now,
      tmdbClient: TmdbClient(
        apiKey: 'tmdb-key',
        httpClient: MockClient((request) async {
          if (revokeDuringSearch) {
            database.setSetting('allowAdultContent', 'false', now: now);
          }
          return http.Response(
            jsonEncode(<String, Object?>{
              'page': 1,
              'results': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 501,
                  'media_type': 'movie',
                  'title': 'Adult Release',
                  'release_date': '2026-01-01',
                  'adult': true,
                },
                if (revokeDuringSearch)
                  <String, Object?>{
                    'id': 502,
                    'media_type': 'movie',
                    'title': 'Adult Release Two',
                    'release_date': '2026-01-02',
                    'adult': true,
                  },
              ],
            }),
            200,
          );
        }),
      ),
      notificationHttpClient: MockClient((request) async {
        notifications.add(jsonDecode(request.body) as Map<String, Object?>);
        return http.Response('{"ok":true}', 200);
      }),
    );
    addTearDown(app.close);

    final owner = database.createInitialAdmin(
      username: 'adult-owner',
      displayName: 'Adult Owner',
      allowAdult: true,
      now: now,
    );
    final rule = database.createWatchRule(
      userId: owner.id,
      name: 'Adult Watch',
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      query: 'adult-q',
      maxPages: 1,
      isAdult: true,
      autoRequest: false,
      now: now,
    );

    // Seed baseline while adult access is still active.
    await app.watchRuleService.runScheduledRules();
    app.discoverService.invalidateCache();

    // Revoke adult access mid-search on next tick; rule must auto-pause and emit zero notifications.
    revokeDuringSearch = true;
    final summary = await app.watchRuleService.runScheduledRules();
    expect(summary['paused'], 1);
    expect(notifications, isEmpty);
    expect(database.getWatchRuleById(rule.id)!.autoPaused, isTrue);
    expect(database.getWatchRuleById(rule.id)!.enabled, isFalse);
  });

  test('WatchRuleService.runScheduledRules stops autoRequest loop on mid-loop policy revocation and retries deferred matches', () async {
    final now = DateTime.utc(2026, 12, 27, 20, 0);
    var dispatches = 0;
    var currentResults = <Map<String, Object?>>[
      <String, Object?>{
        'id': 600,
        'media_type': 'movie',
        'title': 'Baseline Adult Film',
        'release_date': '2026-01-01',
        'adult': true,
      },
    ];
    final database = UniseerrDatabase.inMemory()
      ..setSetting('allowAdultContent', 'true')
      ..createInstance(
        id: 'radarr-adult',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr Adult',
        baseUrl: 'http://radarr-adult:7878',
        apiKey: 'radarr-key',
        mediaTypes: const <MediaType>[MediaType.movie],
        isAdult: true,
        defaultRootFolder: '/movies',
        defaultQualityProfileId: 1,
      );

    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        allowAdultContent: true,
        tmdbApiKey: 'tmdb-key',
        anilistEnabled: false,
      ),
      database: database,
      clock: () => now,
      tmdbClient: TmdbClient(
        apiKey: 'tmdb-key',
        httpClient: MockClient(
          (request) async => http.Response(
            jsonEncode(<String, Object?>{'page': 1, 'results': currentResults}),
            200,
          ),
        ),
      ),
      internalHttpClient: MockClient((request) async {
        if (request.method == 'POST' && request.url.path == '/api/v3/movie') {
          dispatches += 1;
          final body = jsonDecode(request.body) as Map<String, Object?>;
          // Revoke global adult access while match 1's dispatch is in flight.
          if (dispatches == 1) {
            database.setSetting('allowAdultContent', 'false', now: now);
          }
          return http.Response(
            jsonEncode(<String, Object?>{
              'id': 900 + dispatches,
              'title': body['title'],
              'tmdbId': body['tmdbId'],
              'monitored': true,
              'hasFile': false,
            }),
            201,
          );
        }
        return http.Response('[]', 200);
      }),
    );
    addTearDown(app.close);

    final owner = database.createInitialAdmin(
      username: 'auto-adult-admin',
      displayName: 'Auto Adult Admin',
      allowAdult: true,
      now: now,
    );
    final rule = database.createWatchRule(
      userId: owner.id,
      name: 'Auto Adult Movies',
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      query: 'adult-auto',
      maxPages: 1,
      isAdult: true,
      autoRequest: true,
      now: now,
    );

    // Baseline run seeds 600.
    await app.watchRuleService.runScheduledRules();
    app.discoverService.invalidateCache();

    // Run 2 introduces 601 and 602; revocation during 601 must stop before 602,
    // auto-pause the rule, and leave 602 unseen.
    currentResults = <Map<String, Object?>>[
      <String, Object?>{
        'id': 600,
        'media_type': 'movie',
        'title': 'Baseline Adult Film',
        'release_date': '2026-01-01',
        'adult': true,
      },
      <String, Object?>{
        'id': 601,
        'media_type': 'movie',
        'title': 'Adult One',
        'release_date': '2026-01-02',
        'adult': true,
      },
      <String, Object?>{
        'id': 602,
        'media_type': 'movie',
        'title': 'Adult Two',
        'release_date': '2026-01-03',
        'adult': true,
      },
    ];
    final run2 = await app.watchRuleService.runScheduledRules();
    expect(run2['requestsSubmitted'], 1);
    expect(run2['paused'], 1);
    expect(dispatches, 1);
    expect(database.getWatchRuleById(rule.id)!.autoPaused, isTrue);

    // Re-enable adult content and resume rule: 602 must still be unseen and submitted.
    database.setSetting('allowAdultContent', 'true', now: now);
    database.updateWatchRule(
      rule.id,
      enabled: true,
      autoPaused: false,
      now: now,
    );
    final run3 = await app.watchRuleService.runScheduledRules();
    expect(run3['requestsSubmitted'], 1);
    expect(
      database
          .listMediaRequests(allowAdult: true)
          .map((r) => r.externalId)
          .toSet(),
      equals(<String>{'601', '602'}),
    );
  });

  test('WatchRuleService.runScheduledRules skips stale disabled/reclassified rules after async search and protects baseline on HTTP 503', () async {
    final now = DateTime.utc(2026, 12, 27, 20, 0);
    final notifications = <Map<String, Object?>>[];
    var mode = 'healthy';
    late int disabledRuleId;
    late int promotedRuleId;
    final database = UniseerrDatabase.inMemory()
      ..setSetting('allowAdultContent', 'false')
      ..setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw')
      ..setSetting('adultWebhookUrl', 'https://hooks.example.com/adult');

    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        allowAdultContent: false,
        tmdbApiKey: 'tmdb-key',
        anilistEnabled: false,
      ),
      database: database,
      clock: () => now,
      tmdbClient: TmdbClient(
        apiKey: 'tmdb-key',
        httpClient: MockClient((request) async {
          if (mode == '503') {
            return http.Response('upstream down', 503);
          }
          if (mode == 'mutate-mid-search') {
            final q = request.url.queryParameters['query'];
            if (q == 'disable-me') {
              database.updateWatchRule(
                disabledRuleId,
                enabled: false,
                now: now,
              );
            } else if (q == 'promote-me') {
              database.updateWatchRule(promotedRuleId, isAdult: true, now: now);
            }
          }
          return http.Response(
            jsonEncode(<String, Object?>{
              'page': 1,
              'results': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 701,
                  'media_type': 'movie',
                  'title': 'Back Catalog One',
                  'release_date': '2026-01-01',
                  'adult': false,
                },
                if (mode == 'mutate-mid-search')
                  <String, Object?>{
                    'id': 702,
                    'media_type': 'movie',
                    'title': 'New Match',
                    'release_date': '2026-01-02',
                    'adult': false,
                  },
              ],
            }),
            200,
          );
        }),
      ),
      notificationHttpClient: MockClient((request) async {
        notifications.add(jsonDecode(request.body) as Map<String, Object?>);
        return http.Response('{"ok":true}', 200);
      }),
    );
    addTearDown(app.close);

    final owner = database.createInitialAdmin(
      username: 'owner',
      displayName: 'Owner',
      allowAdult: true,
      now: now,
    );
    final disabledRule = database.createWatchRule(
      userId: owner.id,
      name: 'Disable Mid Search',
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      query: 'disable-me',
      maxPages: 1,
      now: now,
    );
    disabledRuleId = disabledRule.id;
    final promotedRule = database.createWatchRule(
      userId: owner.id,
      name: 'Promote Mid Search',
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      query: 'promote-me',
      maxPages: 1,
      now: now,
    );
    promotedRuleId = promotedRule.id;

    // Transient 503 on baseline run must NOT set lastCheckedAt or poison baseline.
    mode = '503';
    await app.watchRuleService.runScheduledRules();
    expect(database.getWatchRuleById(disabledRuleId)!.lastCheckedAt, isNull);
    expect(database.getWatchRuleById(promotedRuleId)!.lastCheckedAt, isNull);

    // Next healthy tick (without manual cache clear — empty 503 wasn't cached!) seeds baseline silently.
    mode = 'healthy';
    await app.watchRuleService.runScheduledRules();
    expect(notifications, isEmpty);
    final seededDisabledAt = database
        .getWatchRuleById(disabledRuleId)!
        .lastCheckedAt;
    final seededPromotedAt = database
        .getWatchRuleById(promotedRuleId)!
        .lastCheckedAt;
    expect(seededDisabledAt, isNotNull);
    expect(seededPromotedAt, isNotNull);

    // Disable one rule and reclassify the other to isAdult=true mid-search.
    app.discoverService.invalidateCache();
    mode = 'mutate-mid-search';
    final runMutated = await app.watchRuleService.runScheduledRules();
    expect(notifications, isEmpty);
    expect(runMutated['paused'], 1);
    expect(database.getWatchRuleById(promotedRuleId)!.autoPaused, isTrue);
    expect(database.getWatchRuleById(promotedRuleId)!.enabled, isFalse);
    expect(
      database.getWatchRuleById(disabledRuleId)!.lastCheckedAt,
      seededDisabledAt,
    );
    expect(
      database.getWatchRuleById(promotedRuleId)!.lastCheckedAt,
      seededPromotedAt,
    );
    expect(
      database.manager.database.select(
        "SELECT 1 FROM watch_rule_matches WHERE external_id = '702';",
      ),
      isEmpty,
    );

    // Manual runRule() during HTTP 503 on an unseeded rule must leave lastCheckedAt null.
    final manualRule = database.createWatchRule(
      userId: owner.id,
      name: 'Manual Baseline',
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      query: 'manual-503',
      maxPages: 1,
      now: now,
    );
    mode = '503';
    await app.watchRuleService.runRule(
      actor: owner,
      serverAllowAdult: false,
      ruleId: manualRule.id,
    );
    expect(database.getWatchRuleById(manualRule.id)!.lastCheckedAt, isNull);
  });

  test('WatchRuleService.runScheduledRules aborts on mid-search or mid-loop parameter changes and never caches partial failures', () async {
    final now = DateTime.utc(2026, 12, 27, 20, 0);
    final notifications = <Map<String, Object?>>[];
    var mutateMidSearch = false;
    var mutateMidLoop = false;
    var dispatches = 0;
    late int adultToSfwRuleId;
    late int queryChangeRuleId;
    late int autoLoopRuleId;

    final database = UniseerrDatabase.inMemory()
      ..setSetting('allowAdultContent', 'true')
      ..setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw')
      ..setSetting('adultWebhookUrl', 'https://hooks.example.com/adult')
      ..createInstance(
        id: 'inkarr-ok',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr OK',
        baseUrl: 'http://inkarr-ok:8092',
        apiKey: 'ink-1',
        mediaTypes: const <MediaType>[MediaType.manga],
      )
      ..createInstance(
        id: 'inkarr-503',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr 503',
        baseUrl: 'http://inkarr-503:8092',
        apiKey: 'ink-2',
        mediaTypes: const <MediaType>[MediaType.manga],
      )
      ..createInstance(
        id: 'radarr-sfw',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr SFW',
        baseUrl: 'http://radarr-sfw:7878',
        apiKey: 'radarr-key',
        mediaTypes: const <MediaType>[MediaType.movie],
        defaultRootFolder: '/movies',
        defaultQualityProfileId: 1,
      );

    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        allowAdultContent: true,
        tmdbApiKey: 'tmdb-key',
        anilistEnabled: false,
      ),
      database: database,
      clock: () => now,
      tmdbClient: TmdbClient(
        apiKey: 'tmdb-key',
        httpClient: MockClient((request) async {
          final q = request.url.queryParameters['query'];
          if (mutateMidSearch) {
            if (q == 'adult-to-sfw') {
              database.updateWatchRule(
                adultToSfwRuleId,
                isAdult: false,
                now: now,
              );
            } else if (q == 'old-query') {
              database.updateWatchRule(
                queryChangeRuleId,
                query: 'new-query',
                now: now,
              );
            }
          }
          if (q == 'auto-loop') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'page': 1,
                'results': <Map<String, Object?>>[
                  <String, Object?>{
                    'id': 811,
                    'media_type': 'movie',
                    'title': 'Loop One',
                    'release_date': '2026-01-01',
                    'adult': false,
                  },
                  if (mutateMidLoop)
                    <String, Object?>{
                      'id': 812,
                      'media_type': 'movie',
                      'title': 'Loop Two',
                      'release_date': '2026-01-02',
                      'adult': false,
                    },
                  if (mutateMidLoop)
                    <String, Object?>{
                      'id': 813,
                      'media_type': 'movie',
                      'title': 'Loop Three',
                      'release_date': '2026-01-03',
                      'adult': false,
                    },
                ],
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode(<String, Object?>{
              'page': 1,
              'results': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 801,
                  'media_type': 'movie',
                  'title': 'Adult Or Old Item',
                  'release_date': '2026-01-01',
                  'adult': q == 'adult-to-sfw',
                },
              ],
            }),
            200,
          );
        }),
      ),
      internalHttpClient: MockClient((request) async {
        if (request.url.host == 'inkarr-503') {
          return http.Response('unavailable', 503);
        }
        if (request.url.host == 'inkarr-ok' &&
            request.url.path == '/api/v1/catalog/search') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'items': <Map<String, Object?>>[
                <String, Object?>{
                  'providerId': 'prov-a',
                  'externalId': 'PARTIAL-1',
                  'title': 'Partial Manga',
                  'contentRating': 'safe',
                },
              ],
            }),
            200,
          );
        }
        if (request.url.host == 'radarr-sfw' &&
            request.method == 'POST' &&
            request.url.path == '/api/v3/movie') {
          dispatches += 1;
          final body = jsonDecode(request.body) as Map<String, Object?>;
          if (dispatches == 1) {
            database.updateWatchRule(
              autoLoopRuleId,
              query: 'auto-loop-changed',
              now: now,
            );
          }
          return http.Response(
            jsonEncode(<String, Object?>{
              'id': 950 + dispatches,
              'title': body['title'],
              'tmdbId': body['tmdbId'],
              'monitored': true,
              'hasFile': false,
            }),
            201,
          );
        }
        return http.Response('[]', 200);
      }),
      notificationHttpClient: MockClient((request) async {
        notifications.add(jsonDecode(request.body) as Map<String, Object?>);
        return http.Response('{"ok":true}', 200);
      }),
    );
    addTearDown(app.close);

    final owner = database.createInitialAdmin(
      username: 'param-owner',
      displayName: 'Param Owner',
      allowAdult: true,
      now: now,
    );

    // Partial multi-upstream failure (inkarr-ok 200 + inkarr-503 503) must NOT cache or poison baseline.
    final partialRuleA = database.createWatchRule(
      userId: owner.id,
      name: 'Partial A',
      mediaType: MediaType.manga,
      providerId: 'prov-a',
      query: 'partial-q',
      maxPages: 1,
      now: now,
    );
    final partialRuleB = database.createWatchRule(
      userId: owner.id,
      name: 'Partial B',
      mediaType: MediaType.manga,
      providerId: 'prov-a',
      query: 'partial-q',
      maxPages: 1,
      now: now,
    );
    await app.watchRuleService.runScheduledRules();
    expect(database.getWatchRuleById(partialRuleA.id)!.lastCheckedAt, isNull);
    expect(database.getWatchRuleById(partialRuleB.id)!.lastCheckedAt, isNull);

    // Mid-search isAdult: true -> false and query change must abort without recording/notifying.
    final adultToSfwRule = database.createWatchRule(
      userId: owner.id,
      name: 'Adult To SFW',
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      query: 'adult-to-sfw',
      maxPages: 1,
      isAdult: true,
      now: now,
    );
    adultToSfwRuleId = adultToSfwRule.id;
    final queryChangeRule = database.createWatchRule(
      userId: owner.id,
      name: 'Query Change',
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      query: 'old-query',
      maxPages: 1,
      now: now,
    );
    queryChangeRuleId = queryChangeRule.id;
    final autoLoopRule = database.createWatchRule(
      userId: owner.id,
      name: 'Auto Loop',
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      query: 'auto-loop',
      maxPages: 1,
      autoRequest: true,
      now: now,
    );
    autoLoopRuleId = autoLoopRule.id;

    // Seed baseline for autoLoopRule while disabling mid-search mutations.
    mutateMidSearch = true;
    await app.watchRuleService.runScheduledRules();
    expect(database.getWatchRuleById(adultToSfwRuleId)!.lastCheckedAt, isNull);
    expect(database.getWatchRuleById(queryChangeRuleId)!.lastCheckedAt, isNull);
    expect(database.getWatchRuleById(autoLoopRuleId)!.lastCheckedAt, isNotNull);
    expect(notifications, isEmpty);

    // Mid-loop query change during autoRequest must stop after dispatch #1 (812), leaving 813 unseen.
    mutateMidSearch = false;
    mutateMidLoop = true;
    app.discoverService.invalidateCache();
    final loopRun = await app.watchRuleService.runScheduledRules();
    expect(loopRun['requestsSubmitted'], 1);
    expect(dispatches, 1);
    expect(
      database.manager.database.select(
        "SELECT 1 FROM watch_rule_matches WHERE rule_id = ? AND external_id = '813';",
        <Object?>[autoLoopRuleId],
      ),
      isEmpty,
    );
  });

  test('WatchRuleService.runRule guards post-search TOCTOU mutations and disabled media domains protect baselines', () async {
    final now = DateTime.utc(2026, 12, 27, 20, 0);
    final notifications = <Map<String, Object?>>[];
    late int deleteRuleId;
    late int editRuleId;
    late int revokeRuleId;
    final database = UniseerrDatabase.inMemory()
      ..setSetting('allowAdultContent', 'true')
      ..setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw')
      ..setSetting('adultWebhookUrl', 'https://hooks.example.com/adult');

    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        allowAdultContent: true,
        tmdbApiKey: 'tmdb-key',
        anilistEnabled: false,
      ),
      database: database,
      clock: () => now,
      tmdbClient: TmdbClient(
        apiKey: 'tmdb-key',
        httpClient: MockClient((request) async {
          final q = request.url.queryParameters['query'];
          if (q == 'delete-mid-run') {
            database.deleteWatchRule(deleteRuleId);
          } else if (q == 'edit-mid-run') {
            database.updateWatchRule(editRuleId, query: 'edited', now: now);
          } else if (q == 'revoke-mid-run') {
            database.setSetting('allowAdultContent', 'false', now: now);
          }
          return http.Response(
            jsonEncode(<String, Object?>{
              'page': 1,
              'results': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 901,
                  'media_type': 'movie',
                  'title': 'Movie Item',
                  'release_date': '2026-01-01',
                  'adult': q == 'revoke-mid-run',
                },
              ],
            }),
            200,
          );
        }),
      ),
      notificationHttpClient: MockClient((request) async {
        notifications.add(jsonDecode(request.body) as Map<String, Object?>);
        return http.Response('{"ok":true}', 200);
      }),
    );
    addTearDown(app.close);

    final owner = database.createInitialAdmin(
      username: 'run-rule-owner',
      displayName: 'Run Rule Owner',
      allowAdult: true,
      now: now,
    );

    // 1. Concurrent delete during runRule() throws NotFoundError (no FK crash).
    final deleteRule = database.createWatchRule(
      userId: owner.id,
      name: 'Delete Mid Run',
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      query: 'delete-mid-run',
      maxPages: 1,
      now: now,
    );
    deleteRuleId = deleteRule.id;
    await expectLater(
      () => app.watchRuleService.runRule(
        actor: owner,
        serverAllowAdult: true,
        ruleId: deleteRuleId,
      ),
      throwsA(isA<NotFoundError>()),
    );

    // 2. Concurrent query edit during runRule() throws ConflictError without writing matches/lastCheckedAt.
    final editRule = database.createWatchRule(
      userId: owner.id,
      name: 'Edit Mid Run',
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      query: 'edit-mid-run',
      maxPages: 1,
      now: now,
    );
    editRuleId = editRule.id;
    await expectLater(
      () => app.watchRuleService.runRule(
        actor: owner,
        serverAllowAdult: true,
        ruleId: editRuleId,
      ),
      throwsA(isA<ConflictError>()),
    );
    expect(database.getWatchRuleById(editRuleId)!.lastCheckedAt, isNull);
    expect(
      database.manager.database.select(
        'SELECT 1 FROM watch_rule_matches WHERE rule_id = ?;',
        <Object?>[editRuleId],
      ),
      isEmpty,
    );

    // 3. Concurrent adult revocation during runRule() pauses the rule and throws ForbiddenError.
    final revokeRule = database.createWatchRule(
      userId: owner.id,
      name: 'Revoke Mid Run',
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      query: 'revoke-mid-run',
      maxPages: 1,
      isAdult: true,
      now: now,
    );
    revokeRuleId = revokeRule.id;
    await expectLater(
      () => app.watchRuleService.runRule(
        actor: owner,
        serverAllowAdult: true,
        ruleId: revokeRuleId,
      ),
      throwsA(
        isA<ForbiddenError>().having(
          (error) => error.code,
          'code',
          'adult_policy_denied',
        ),
      ),
    );
    expect(database.getWatchRuleById(revokeRuleId)!.autoPaused, isTrue);
    expect(database.getWatchRuleById(revokeRuleId)!.enabled, isFalse);
    expect(database.getWatchRuleById(revokeRuleId)!.lastCheckedAt, isNull);
    expect(
      database.manager.database.select(
        'SELECT 1 FROM watch_rule_matches WHERE rule_id = ?;',
        <Object?>[revokeRuleId],
      ),
      isEmpty,
    );

    // 4. Disabled media domain keeps lastCheckedAt null across scheduled and manual runs,
    // and silently seeds baseline once re-enabled.
    database.setSetting('allowAdultContent', 'true', now: now);
    database.setSetting('enabledDomains', 'tv', now: now);
    final movieRule = database.createWatchRule(
      userId: owner.id,
      name: 'Movie Domain Disabled',
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      query: 'domain-test',
      maxPages: 1,
      now: now,
    );
    await app.watchRuleService.runScheduledRules();
    expect(database.getWatchRuleById(movieRule.id)!.lastCheckedAt, isNull);
    await app.watchRuleService.runRule(
      actor: owner,
      serverAllowAdult: true,
      ruleId: movieRule.id,
    );
    expect(database.getWatchRuleById(movieRule.id)!.lastCheckedAt, isNull);

    database.setSetting('enabledDomains', 'movie,tv', now: now);
    await app.watchRuleService.runScheduledRules();
    expect(database.getWatchRuleById(movieRule.id)!.lastCheckedAt, isNotNull);
    expect(notifications, isEmpty);
    expect(database.listMediaRequests(allowAdult: true), isEmpty);
  });

  test('WatchRuleService.updateRule resets baseline when query, isAdult, or maxPages expands while preserving seen matches', () async {
    final now = DateTime.utc(2026, 12, 27, 20, 0);
    final notifications = <Map<String, Object?>>[];
    final database = UniseerrDatabase.inMemory()
      ..setSetting('allowAdultContent', 'true')
      ..setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw')
      ..setSetting('adultWebhookUrl', 'https://hooks.example.com/adult');

    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        allowAdultContent: true,
        tmdbApiKey: 'tmdb-key',
        anilistEnabled: false,
      ),
      database: database,
      clock: () => now,
      tmdbClient: TmdbClient(
        apiKey: 'tmdb-key',
        httpClient: MockClient((request) async {
          final q = request.url.queryParameters['query'];
          return http.Response(
            jsonEncode(<String, Object?>{
              'page': 1,
              'results': <Map<String, Object?>>[
                <String, Object?>{
                  'id': q == 'dune' ? 1001 : 1002,
                  'media_type': 'movie',
                  'title': q == 'dune'
                      ? 'Dune Back Catalog'
                      : 'Star Wars Back Catalog',
                  'release_date': '2026-01-01',
                  'adult': false,
                },
              ],
            }),
            200,
          );
        }),
      ),
      notificationHttpClient: MockClient((request) async {
        notifications.add(jsonDecode(request.body) as Map<String, Object?>);
        return http.Response('{"ok":true}', 200);
      }),
    );
    addTearDown(app.close);

    final owner = database.createInitialAdmin(
      username: 'update-owner',
      displayName: 'Update Owner',
      allowAdult: true,
      now: now,
    );
    final rule = database.createWatchRule(
      userId: owner.id,
      name: 'Seeded Rule',
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      query: 'dune',
      maxPages: 1,
      autoRequest: false,
      now: now,
    );

    // Seed initial baseline for query="dune" (records match 1001).
    await app.watchRuleService.runScheduledRules();
    final seededAt = database.getWatchRuleById(rule.id)!.lastCheckedAt;
    expect(seededAt, isNotNull);

    // Toggling autoRequest alone must keep lastCheckedAt intact.
    app.watchRuleService.updateRule(
      actor: owner,
      serverAllowAdult: true,
      ruleId: rule.id,
      payload: const <String, Object?>{'autoRequest': true},
    );
    expect(database.getWatchRuleById(rule.id)!.lastCheckedAt, seededAt);

    // Changing query resets lastCheckedAt to null; next run seeds silently while keeping 1001 recorded.
    app.watchRuleService.updateRule(
      actor: owner,
      serverAllowAdult: true,
      ruleId: rule.id,
      payload: const <String, Object?>{
        'query': 'star wars',
        'autoRequest': false,
      },
    );
    expect(database.getWatchRuleById(rule.id)!.lastCheckedAt, isNull);
    await app.watchRuleService.runScheduledRules();
    expect(database.getWatchRuleById(rule.id)!.lastCheckedAt, isNotNull);
    expect(notifications, isEmpty);
    expect(
      database.manager.database.select(
        "SELECT 1 FROM watch_rule_matches WHERE rule_id = ? AND external_id = '1001';",
        <Object?>[rule.id],
      ),
      hasLength(1),
    );

    // Flipping isAdult resets lastCheckedAt to null and re-seeds silently.
    app.watchRuleService.updateRule(
      actor: owner,
      serverAllowAdult: true,
      ruleId: rule.id,
      payload: const <String, Object?>{'isAdult': true},
    );
    expect(database.getWatchRuleById(rule.id)!.lastCheckedAt, isNull);
    await app.watchRuleService.runScheduledRules();
    expect(database.getWatchRuleById(rule.id)!.lastCheckedAt, isNotNull);
    expect(notifications, isEmpty);

    // Increasing maxPages resets lastCheckedAt to null and re-seeds silently.
    app.watchRuleService.updateRule(
      actor: owner,
      serverAllowAdult: true,
      ruleId: rule.id,
      payload: const <String, Object?>{'maxPages': 2},
    );
    expect(database.getWatchRuleById(rule.id)!.lastCheckedAt, isNull);
    await app.watchRuleService.runScheduledRules();
    expect(database.getWatchRuleById(rule.id)!.lastCheckedAt, isNotNull);
    expect(notifications, isEmpty);
  });

  test('WatchRuleService.runScheduledRules handles concurrent rule deletion during autoRequest without FK errors', () async {
    final now = DateTime.utc(2026, 12, 27, 20, 0);
    var dispatches = 0;
    var includeNewMatches = false;
    late int ruleId;
    final database = UniseerrDatabase.inMemory()
      ..createInstance(
        id: 'radarr-sfw',
        kind: ServiceInstanceKind.radarr,
        name: 'Radarr SFW',
        baseUrl: 'http://radarr-sfw:7878',
        apiKey: 'radarr-key',
        mediaTypes: const <MediaType>[MediaType.movie],
        defaultRootFolder: '/movies',
        defaultQualityProfileId: 1,
      );

    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        tmdbApiKey: 'tmdb-key',
        anilistEnabled: false,
      ),
      database: database,
      clock: () => now,
      tmdbClient: TmdbClient(
        apiKey: 'tmdb-key',
        httpClient: MockClient(
          (request) async => http.Response(
            jsonEncode(<String, Object?>{
              'page': 1,
              'results': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 1100,
                  'media_type': 'movie',
                  'title': 'Baseline',
                  'release_date': '2026-01-01',
                  'adult': false,
                },
                if (includeNewMatches)
                  <String, Object?>{
                    'id': 1101,
                    'media_type': 'movie',
                    'title': 'First Match',
                    'release_date': '2026-01-02',
                    'adult': false,
                  },
                if (includeNewMatches)
                  <String, Object?>{
                    'id': 1102,
                    'media_type': 'movie',
                    'title': 'Second Match',
                    'release_date': '2026-01-03',
                    'adult': false,
                  },
              ],
            }),
            200,
          ),
        ),
      ),
      internalHttpClient: MockClient((request) async {
        if (request.method == 'POST' && request.url.path == '/api/v3/movie') {
          dispatches += 1;
          final body = jsonDecode(request.body) as Map<String, Object?>;
          if (dispatches == 1) {
            database.deleteWatchRule(ruleId);
          }
          return http.Response(
            jsonEncode(<String, Object?>{
              'id': 970 + dispatches,
              'title': body['title'],
              'tmdbId': body['tmdbId'],
              'monitored': true,
              'hasFile': false,
            }),
            201,
          );
        }
        return http.Response('[]', 200);
      }),
    );
    addTearDown(app.close);

    final owner = database.createInitialAdmin(
      username: 'delete-auto-owner',
      displayName: 'Delete Auto Owner',
      now: now,
    );
    final rule = database.createWatchRule(
      userId: owner.id,
      name: 'Auto Delete Rule',
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      query: 'auto-delete',
      maxPages: 1,
      autoRequest: true,
      now: now,
    );
    ruleId = rule.id;

    // Seed baseline silently.
    await app.watchRuleService.runScheduledRules();
    app.discoverService.invalidateCache();

    // Deleting the rule during dispatch #1 must not raise an FK error or dispatch #2.
    includeNewMatches = true;
    final summary = await app.watchRuleService.runScheduledRules();
    expect(summary['errors'], 0);
    expect(summary['requestsSubmitted'], 1);
    expect(dispatches, 1);
    expect(database.getWatchRuleById(ruleId), isNull);
  });

  test('WatchRuleService.runRule does not swallow unseen post-baseline matches before scheduled runs', () async {
    final now = DateTime.utc(2026, 12, 27, 20, 0);
    final notifications = <Map<String, Object?>>[];
    var includeNewMatch = false;
    final database = UniseerrDatabase.inMemory()
      ..setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw');

    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        tmdbApiKey: 'tmdb-key',
        anilistEnabled: false,
      ),
      database: database,
      clock: () => now,
      tmdbClient: TmdbClient(
        apiKey: 'tmdb-key',
        httpClient: MockClient(
          (request) async => http.Response(
            jsonEncode(<String, Object?>{
              'page': 1,
              'results': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 1200,
                  'media_type': 'movie',
                  'title': 'Seeded Movie',
                  'release_date': '2026-01-01',
                  'adult': false,
                },
                if (includeNewMatch)
                  <String, Object?>{
                    'id': 1201,
                    'media_type': 'movie',
                    'title': 'New Unseen Movie',
                    'release_date': '2026-01-02',
                    'adult': false,
                  },
              ],
            }),
            200,
          ),
        ),
      ),
      notificationHttpClient: MockClient((request) async {
        notifications.add(jsonDecode(request.body) as Map<String, Object?>);
        return http.Response('{"ok":true}', 200);
      }),
    );
    addTearDown(app.close);

    final owner = database.createInitialAdmin(
      username: 'manual-after-seed',
      displayName: 'Manual After Seed',
      now: now,
    );
    final rule = database.createWatchRule(
      userId: owner.id,
      name: 'Post-Baseline Rule',
      mediaType: MediaType.movie,
      providerId: 'tmdb',
      query: 'post-baseline',
      maxPages: 1,
      autoRequest: false,
      now: now,
    );

    // Seed baseline silently via manual runRule() (lastCheckedAt was null).
    await app.watchRuleService.runRule(
      actor: owner,
      serverAllowAdult: false,
      ruleId: rule.id,
    );
    expect(database.getWatchRuleById(rule.id)!.lastCheckedAt, isNotNull);

    // Introduce new match 1201; manual runRule() must return it WITHOUT consuming it.
    includeNewMatch = true;
    app.discoverService.invalidateCache();
    final manual = await app.watchRuleService.runRule(
      actor: owner,
      serverAllowAdult: false,
      ruleId: rule.id,
    );
    expect((manual['matches'] as List), hasLength(2));
    expect(notifications, isEmpty);

    // Subsequent scheduled tick must still emit notification for 1201.
    final scheduled = await app.watchRuleService.runScheduledRules();
    expect(scheduled['notificationsSent'], 1);
    expect(notifications, hasLength(1));
  });
}
