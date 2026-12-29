import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as path;
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr/uniseerr.dart';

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
      ..instances.createInstance(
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
      librarySyncInterval: Duration.zero,
      requestPollInterval: Duration.zero,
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

  test('Removed watch-rules endpoint returns 404 and legacy watch_rules rows open cleanly', () async {
    final dbPath = path.join(tempDir.path, 'legacy_watch_rules.db');
    final created = UniseerrDatabase.open(dbPath);
    final admin = created.users.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
    );
    created.manager.database.execute(
      '''
      INSERT INTO watch_rules (
        user_id, name, media_type, provider_id, query, max_pages,
        is_adult, auto_request, enabled, auto_paused, created_at, updated_at
      ) VALUES (?, 'Legacy Rule', 'movie', 'tmdb', 'dune', 2, 0, 0, 1, 0,
                '2026-01-01T00:00:00.000000Z', '2026-01-01T00:00:00.000000Z');
      ''',
      <Object?>[admin.id],
    );
    created.close();

    final reopened = UniseerrDatabase.open(dbPath);
    addTearDown(reopened.close);
    final rows = reopened.manager.database.select(
      'SELECT name FROM watch_rules;',
    );
    expect(rows.map((row) => row['name']), <Object?>['Legacy Rule']);

    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, anilistEnabled: false),
      database: reopened,
    );
    addTearDown(app.close);

    final apiKey =
        app.authService.createPersonalApiKey(user: admin, name: 'test')['key']
            as String;
    final response = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8080/api/v1/watch-rules'),
        headers: <String, String>{'x-api-key': apiKey},
      ),
    );
    expect(response.statusCode, 404);
  });

  test('UniseerrApp.dispose awaits in-flight scheduler tick before closing database and is idempotent', () async {
    final firstSyncStarted = Completer<void>();
    final releaseFirstSync = Completer<void>();
    var syncCalls = 0;

    final app = UniseerrApp.create(
      config: UniseerrConfig(
        configDir: tempDir.path,
        anilistEnabled: false,
        librarySyncIntervalMinutes: 0,
        requestPollIntervalSeconds: 0,
      ),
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

    app.database.instances.createInstance(
      id: 'jellyfin-dispose',
      kind: ServiceInstanceKind.jellyfin,
      name: 'Jellyfin',
      baseUrl: 'http://jellyfin:8096',
      apiKey: 'jf-key',
    );
    app.portalScheduler.start();

    final tickFuture = app.portalScheduler.runLibrarySyncTick();
    await firstSyncStarted.future;
    expect(syncCalls, 1);

    var disposeFinished = false;
    final disposeFuture = app.dispose().then((_) {
      disposeFinished = true;
    });
    expect(disposeFinished, isFalse);
    // Owned DB must stay open until the in-flight tick completes.
    expect(app.database.instances.listInstances(), hasLength(1));

    releaseFirstSync.complete();
    await tickFuture;
    await disposeFuture;
    expect(disposeFinished, isTrue);

    // Owned DB is now closed after dispose completes.
    expect(
      () => app.database.instances.listInstances(),
      throwsA(isA<Object>()),
    );

    // Calling dispose() and close() repeatedly must be safely idempotent.
    await app.dispose();
    app.close();
    await app.dispose();
  });
}
