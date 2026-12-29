import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:test/test.dart';
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/src/errors/domain_errors.dart';
import 'package:uniseerr_core/src/storage/sqlite_helpers.dart';
import 'package:uniseerr_core/src/storage/ttl_cache.dart';

import 'test_support.dart';

void main() {
  group('SqliteDatabaseManager', () {
    late Directory tempDirectory;

    setUp(() {
      tempDirectory = createPackageTestTempDir('uniseerr_sqlite_');
    });

    test('opens file database with WAL, foreign keys, busy timeout, and migrations', () {
      final dbPath = path.join(tempDirectory.path, 'nested', 'state.db');
      final manager = SqliteDatabaseManager.open(dbPath);
      addTearDown(manager.close);

      expect(File(dbPath).existsSync(), isTrue);
      if (!Platform.isWindows) {
        expect(File(dbPath).statSync().mode & 0x1FF, 0x180);
        for (final sidecarPath in <String>['$dbPath-wal', '$dbPath-shm']) {
          final sidecar = File(sidecarPath);
          if (sidecar.existsSync()) {
            expect(sidecar.statSync().mode & 0x1FF, 0x180);
          }
        }
      }
      expect(
        manager.database.select('PRAGMA journal_mode;').first.values.first,
        'wal',
      );
      expect(
        manager.database.select('PRAGMA foreign_keys;').first.values.first,
        1,
      );
      expect(
        manager.database.select('PRAGMA busy_timeout;').first.values.first,
        5000,
      );

      final migrations = <DatabaseMigration>[
        DatabaseMigration(
          version: 2,
          description: 'create child table',
          up: (db) => db.execute(
            'CREATE TABLE items ('
            '  id INTEGER PRIMARY KEY,'
            '  parent_id INTEGER NOT NULL REFERENCES parents(id)'
            ');',
          ),
        ),
        DatabaseMigration(
          version: 1,
          description: 'create parent table',
          up: (db) => db.execute(
            'CREATE TABLE parents (id INTEGER PRIMARY KEY, name TEXT NOT NULL);',
          ),
        ),
      ];

      expect(manager.migrate(migrations), 2);
      expect(manager.schemaVersion, 2);
      // Idempotent rerun applies zero migrations.
      expect(manager.migrate(migrations), 0);

      // Foreign key enforcement works.
      expect(
        () => manager.database.execute(
          'INSERT INTO items (id, parent_id) VALUES (1, 999);',
        ),
        throwsA(isA<Exception>()),
      );
    });

    test('runInImmediateTransaction commits and rolls back on failure', () {
      final manager = SqliteDatabaseManager.inMemory();
      addTearDown(manager.close);

      manager.database.execute(
        'CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL);',
      );

      manager.runInImmediateTransaction((db) {
        db.execute("INSERT INTO notes (id, body) VALUES (1, 'saved');");
      });

      expect(
        () => manager.runInImmediateTransaction((db) {
          db.execute("INSERT INTO notes (id, body) VALUES (2, 'rolled back');");
          throw StateError('abort');
        }),
        throwsA(isA<StateError>()),
      );

      final rows = manager.database.select('SELECT id, body FROM notes;');
      expect(rows, hasLength(1));
      expect(rows.first['body'], 'saved');
    });

    test(
      'runInImmediateTransaction recovers cleanly when BEGIN IMMEDIATE fails',
      () {
        final dbPath = path.join(tempDirectory.path, 'busy.db');
        final first = SqliteDatabaseManager.open(
          dbPath,
          busyTimeoutMilliseconds: 0,
        );
        final second = SqliteDatabaseManager.open(
          dbPath,
          busyTimeoutMilliseconds: 0,
        );
        addTearDown(first.close);
        addTearDown(second.close);

        first.database.execute('CREATE TABLE items (id INTEGER PRIMARY KEY);');
        first.database.execute('BEGIN IMMEDIATE;');
        try {
          expect(
            () => second.runInImmediateTransaction((db) {
              db.execute('INSERT INTO items (id) VALUES (1);');
            }),
            throwsA(isA<Exception>()),
          );
        } finally {
          first.database.execute('ROLLBACK;');
        }

        // Must not be stuck in _inTransaction == true after failed BEGIN IMMEDIATE.
        second.runInImmediateTransaction((db) {
          db.execute('INSERT INTO items (id) VALUES (2);');
        });
        final rows = second.database.select('SELECT id FROM items;');
        expect(rows.map((row) => row['id']).toList(), <int>[2]);
      },
    );

    test('rejects duplicate and non-positive migration versions', () {
      final manager = SqliteDatabaseManager.inMemory();
      addTearDown(manager.close);

      expect(
        () => manager.migrate(<DatabaseMigration>[
          DatabaseMigration(version: 0, description: 'bad', up: (_) {}),
        ]),
        throwsArgumentError,
      );
      expect(
        () => manager.migrate(<DatabaseMigration>[
          DatabaseMigration(version: 1, description: 'a', up: (_) {}),
          DatabaseMigration(version: 1, description: 'b', up: (_) {}),
        ]),
        throwsArgumentError,
      );
      expect(
        () => manager.runInImmediateTransaction((database) {
          database.execute('CREATE TABLE should_rollback (id INTEGER);');
          return Future<void>.value();
        }),
        throwsA(isA<StateError>()),
      );
      expect(
        manager.database.select(
          "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'should_rollback';",
        ),
        isEmpty,
      );
    });
  });

  group('TtlCache', () {
    test(
      'enforces TTL expiration, LRU eviction, prefix invalidation, and clear',
      () {
        var now = DateTime.utc(2026, 6, 1, 12, 0, 0);
        final cache = TtlCache<String, String>(
          maxEntries: 2,
          defaultTtl: const Duration(seconds: 60),
          clock: () => now,
        );

        cache.set('user:1', 'alice');
        cache.set('user:2', 'bob', ttl: const Duration(seconds: 10));
        // Touch user:1 so user:2 becomes LRU.
        expect(cache.get('user:1'), 'alice');
        cache.set('item:1', 'book');
        expect(cache.containsKey('user:1'), isTrue);
        expect(cache.containsKey('user:2'), isFalse);
        expect(cache.containsKey('item:1'), isTrue);

        // TTL expiration removes stale entry.
        now = now.add(const Duration(seconds: 61));
        expect(cache.get('user:1'), isNull);
        expect(cache.length, 0);

        cache.set('user:10', 'carol');
        cache.set('user:11', 'dave');
        expect(cache.invalidatePrefix('user:'), 2);
        expect(cache.length, 0);

        cache.set('other:1', 'value');
        cache.clear();
        expect(cache.length, 0);
      },
    );
  });

  group('formatSqliteUtcTimestamp', () {
    test(
      'pads fractional seconds to 6 digits for lexicographic UTC ordering',
      () {
        final exactMillisecond = DateTime.utc(2026, 12, 26, 18, 5, 59, 807, 0);
        final plusFifteenMicros = DateTime.utc(
          2026,
          12,
          26,
          18,
          5,
          59,
          807,
          15,
        );
        final exactSecond = DateTime.utc(2026, 12, 26, 18, 5, 59, 0, 0);

        expect(
          formatSqliteUtcTimestamp(exactSecond),
          '2026-12-26T18:05:59.000000Z',
        );
        expect(
          formatSqliteUtcTimestamp(exactMillisecond),
          '2026-12-26T18:05:59.807000Z',
        );
        expect(
          formatSqliteUtcTimestamp(plusFifteenMicros),
          '2026-12-26T18:05:59.807015Z',
        );
        expect(
          formatSqliteUtcTimestamp(exactMillisecond)
              .compareTo(formatSqliteUtcTimestamp(plusFifteenMicros)),
          lessThan(0),
        );
        expect(
          formatSqliteUtcTimestamp(exactSecond)
              .compareTo(formatSqliteUtcTimestamp(exactMillisecond)),
          lessThan(0),
        );
      },
    );
  });

  group('JobQueueRepository', () {
    late SqliteDatabaseManager manager;
    late JobQueueRepository jobs;

    setUp(() {
      manager = SqliteDatabaseManager.inMemory();
      manager.database.execute('''
        CREATE TABLE job_queue (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          job_type TEXT NOT NULL,
          payload_json TEXT NOT NULL,
          status TEXT NOT NULL,
          attempts INTEGER NOT NULL DEFAULT 0,
          max_attempts INTEGER NOT NULL DEFAULT 3,
          next_run_at TEXT NOT NULL,
          last_error TEXT,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL
        );
      ''');
      jobs = JobQueueRepository(manager);
    });

    tearDown(() {
      manager.close();
    });

    test('claims exact-millisecond jobs immediately and respects microsecond order', () {
      final exactMillisecond = DateTime.utc(2026, 12, 26, 18, 5, 59, 807, 0);
      final plusFifteenMicros = DateTime.utc(2026, 12, 26, 18, 5, 59, 807, 15);

      final exactJob = jobs.enqueue(
        jobType: 'exact',
        payload: const <String, Object?>{'id': 'exact'},
        nextRunAt: exactMillisecond,
      );
      expect(jobs.claimNextDue(now: plusFifteenMicros)?.id, exactJob.id);

      final futureJob = jobs.enqueue(
        jobType: 'future',
        payload: const <String, Object?>{'id': 'future'},
        nextRunAt: plusFifteenMicros,
      );
      expect(jobs.claimNextDue(now: exactMillisecond), isNull);
      expect(jobs.claimNextDue(now: plusFifteenMicros)?.id, futureJob.id);
    });

    test(
      'reschedule and rescheduleWithPayload claim exact-millisecond timestamps',
      () {
        final exactMillisecond = DateTime.utc(2026, 12, 26, 18, 5, 59, 807, 0);
        final plusOneMicro = DateTime.utc(2026, 12, 26, 18, 5, 59, 807, 1);

        final job = jobs.enqueue(
          jobType: 'retry',
          payload: const <String, Object?>{'step': 1},
          nextRunAt: exactMillisecond,
        );
        jobs.reschedule(id: job.id, nextRunAt: exactMillisecond, error: 'boom');
        expect(jobs.claimNextDue(now: plusOneMicro)?.id, job.id);

        jobs.rescheduleWithPayload(
          job.id,
          payload: const <String, Object?>{'step': 2},
          nextRunAt: exactMillisecond,
        );
        final claimed = jobs.claimNextDue(now: plusOneMicro);
        expect(claimed?.id, job.id);
        expect(claimed?.payload['step'], 2);
      },
    );

    test(
      'normalizes legacy 24-char and 20-char next_run_at rows chronologically',
      () {
        final plusFifteenMicros = DateTime.utc(
          2026,
          12,
          26,
          18,
          5,
          59,
          807,
          15,
        );
        manager.database.execute(
          'INSERT INTO job_queue (job_type, payload_json, status, attempts, max_attempts, next_run_at, last_error, created_at, updated_at) '
          "VALUES ('legacy_ms', '{}', 'pending', 0, 3, '2026-12-26T18:05:59.807Z', NULL, '2026-12-26T18:05:59.807Z', '2026-12-26T18:05:59.807Z');",
        );
        manager.database.execute(
          'INSERT INTO job_queue (job_type, payload_json, status, attempts, max_attempts, next_run_at, last_error, created_at, updated_at) '
          "VALUES ('legacy_sec', '{}', 'pending', 0, 3, '2026-12-26T18:05:59Z', NULL, '2026-12-26T18:05:59Z', '2026-12-26T18:05:59Z');",
        );

        final first = jobs.claimNextDue(now: plusFifteenMicros);
        final second = jobs.claimNextDue(now: plusFifteenMicros);
        expect(first?.jobType, 'legacy_sec');
        expect(second?.jobType, 'legacy_ms');
        expect(jobs.claimNextDue(now: plusFifteenMicros), isNull);
      },
    );
  });

  group('escapeSqlLikePattern and SettingsRepository.applyChanges', () {
    test('escapeSqlLikePattern escapes backslash, percent, and underscore', () {
      expect(escapeSqlLikePattern(r'100%_raw\name'), r'100\%\_raw\\name');
      expect(escapeSqlLikePattern('plain'), 'plain');
    });

    test('applyChanges commits atomically with injected clock and rolls back on error', () {
      final manager = SqliteDatabaseManager.inMemory();
      addTearDown(manager.close);
      createArrCoreTables(manager.database);
      var now = DateTime.utc(2026, 7, 1, 8, 30, 0);
      final repository = SettingsRepository(manager, clock: () => now);

      repository.applyChanges(const <String, String?>{
        'theme': 'dark',
        'locale': 'en',
      });
      expect(repository.getAll(), <String, String>{
        'locale': 'en',
        'theme': 'dark',
      });
      final row = manager.database.select(
        "SELECT updated_at FROM app_settings WHERE key = 'theme';",
      );
      expect(row.first['updated_at'], formatSqliteUtcTimestamp(now));

      now = now.add(const Duration(minutes: 5));
      expect(
        () => repository.applyChanges(const <String, String?>{
          'theme': 'light',
          '   ': 'invalid',
        }),
        throwsA(isA<ValidationError>()),
      );
      // Rollback must preserve prior value and keep unrelated key untouched.
      expect(repository.get('theme'), 'dark');
      expect(repository.get('locale'), 'en');

      repository.applyChanges(const <String, String?>{
        'theme': 'light',
        'locale': null,
      });
      expect(repository.getAll(), <String, String>{'theme': 'light'});
    });
  });
}
